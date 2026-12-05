import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../ble/ble_logging.dart';
import '../ble/ble_types.dart';
import '../ble/flutter_blue_plus_transport.dart';
import '../ble/limitless_connection.dart';
import 'audio_frame.dart';
import 'frame_factory.dart';
import 'recording_store.dart';

/// Orchestrates M0/M1 capture: connect → handshake (inside the connection) →
/// subscribe to live audio + backlog flash pages → append losslessly to the
/// store. Pure wiring; the testable logic lives in [FrameFactory],
/// `FrameStitcher` and `ConversationSegmenter`.
///
/// Memory: nothing here grows with recording length. Frames go straight to
/// disk; the merged timeline is built from the stored index when needed
/// (`RecordingStore.loadFrames` + `FrameStitcher.stitch`), never kept in RAM
/// for the whole session.
class RecordingController {
  /// How often backlog pages are drained from LimitlessDeviceConnection.
  static const Duration batchDrainInterval = Duration(seconds: 5);

  /// How often live-delivery statistics are logged.
  static const Duration liveStatsInterval = Duration(minutes: 1);

  LimitlessDeviceConnection? _conn;
  FlutterBluePlusTransport? _transport;
  RecordingStore? _store;
  FrameFactory? _frames;

  StreamSubscription? _audioSub;
  StreamSubscription? _flashSub;
  Timer? _batchDrainTimer;
  Timer? _liveStatsTimer;

  // Live frames that arrived in the current event-loop turn (one BLE payload
  // = one burst); timestamped together by FrameFactory.liveBurst.
  final List<List<int>> _liveBurst = [];
  int _liveBurstArrivalMs = 0;

  final ValueNotifier<DeviceConnectionState> connectionState =
      ValueNotifier(DeviceConnectionState.disconnected);
  final ValueNotifier<int> bytesReceived = ValueNotifier(0);
  final ValueNotifier<int> framesReceived = ValueNotifier(0);
  final ValueNotifier<int> batteryLevel = ValueNotifier(-1);
  final ValueNotifier<bool> backlogSyncing = ValueNotifier(false);
  final ValueNotifier<String?> sessionDir = ValueNotifier(null);
  final ValueNotifier<String> status = ValueNotifier('idle');

  RecordingSession? get session => _store?.session;

  /// Connect to [deviceId], run the handshake, and start capturing.
  ///
  /// After this succeeds, link drops are handled by the transport (automatic
  /// reconnect with backoff) and capture continues into the same session.
  Future<void> connect(String deviceId) async {
    if (_conn != null) {
      throw StateError('Already connected/connecting — disconnect first.');
    }
    status.value = 'connecting';
    try {
      final dir = await getApplicationDocumentsDirectory();
      _store = RecordingStore(dir);
      final session = await _store!.startSession();
      sessionDir.value = session.dir;
      _frames = FrameFactory(streamEpochMs: DateTime.now().millisecondsSinceEpoch);

      _transport = FlutterBluePlusTransport(deviceId, requiresBond: true);
      _conn = LimitlessDeviceConnection(_transport!);

      await _conn!.connect(onConnectionStateChanged: (id, s) {
        Logger.info('RecordingController: $id is now ${s.name}');
        connectionState.value = s;
      });
      connectionState.value = DeviceConnectionState.connected;

      _audioSub = await _conn!.performGetBleAudioBytesListener(
        onAudioBytesReceived: _onLiveFrame,
      );
      if (_audioSub == null) {
        throw StateError('Audio listener unavailable: device not initialized');
      }
      _flashSub = _conn!.getFlashPageStream().listen(_onFlashPage);
      _batchDrainTimer = Timer.periodic(batchDrainInterval, (_) => _drainBatchPages());
      _liveStatsTimer = Timer.periodic(liveStatsInterval, (_) => _logLiveStats());
    } catch (e, st) {
      Logger.error('RecordingController: connect to $deviceId failed: $e\n$st');
      // Tear everything down so no orphaned link / reconnect loop survives.
      await disconnect();
      status.value = 'connect failed';
      rethrow;
    }

    try {
      batteryLevel.value = await _conn!.performRetrieveBatteryLevel();
    } catch (e) {
      Logger.warning('RecordingController: battery read failed: $e');
    }

    status.value = 'recording';
  }

  void _onLiveFrame(List<int> bytes) {
    if (_liveBurst.isEmpty) {
      _liveBurstArrivalMs = DateTime.now().millisecondsSinceEpoch;
      // Runs after every frame of this payload has been delivered (they come
      // as microtasks of the same event-loop turn).
      Timer.run(_flushLiveBurst);
    }
    _liveBurst.add(bytes);
  }

  void _flushLiveBurst() {
    if (_liveBurst.isEmpty) return;
    final packets = List<List<int>>.of(_liveBurst);
    _liveBurst.clear();
    final factory = _frames;
    if (factory == null) {
      Logger.error('RecordingController: ${packets.length} live frames arrived after capture '
          'stopped; not stored');
      return;
    }
    factory.liveBurst(packets, receivedAtMs: _liveBurstArrivalMs).forEach(_ingest);
  }

  void _logLiveStats() {
    final stats = _frames?.takeLiveStats();
    if (stats != null) Logger.info('RecordingController: live delivery, last minute: $stats');
  }

  void _onFlashPage(Map<String, dynamic> page) {
    final frames = FrameFactory.fromFlashPage(
      page,
      receivedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    frames.forEach(_ingest);
  }

  void _ingest(AudioFrame frame) {
    bytesReceived.value += frame.bytes.length;
    framesReceived.value += 1;
    // Persist losslessly; never silently swallow a write error.
    _store?.append(frame).catchError((Object e, StackTrace st) {
      Logger.error('RecordingController: RecordingStore.append FAILED for $frame: $e\n$st');
      status.value = 'WRITE ERROR: $e';
    });
  }

  /// LimitlessDeviceConnection (Omi, verbatim) also keeps every received flash
  /// page in an internal list until its consumer calls
  /// `extractFramesWithSessionInfo()` — Omi polls that; we take pages from
  /// `getFlashPageStream()` instead (per-page timestamps), so without draining
  /// that list holds the entire backlog in RAM.
  ///
  /// Every page in the list was already delivered on the stream (and written
  /// to disk) — both happen together in `_handleStorageBuffer`, and the stream
  /// listener runs before this timer — so the returned frames are discarded.
  /// Only called in batch mode: in real-time mode the same method consumes a
  /// different buffer (see docs/ble-protocol.md, open question 6).
  void _drainBatchPages() {
    final conn = _conn;
    if (conn == null || !conn.isBatchMode) return;
    final drained = conn.extractFramesWithSessionInfo();
    if (drained == null) return;
    Logger.debug('RecordingController: drained batch buffer — '
        '${(drained['opus_frames'] as List).length} frames already stored, '
        'max page index ${drained['max_index']} (not ACKed yet: open question 1)');
  }

  /// The pendant's flash storage (oldest/newest page, free/total pages,
  /// current storage session), or null if not connected / no answer. Shows
  /// whether a backlog is waiting before pulling it.
  Future<Map<String, int>?> pendantStorageStatus() async {
    final conn = _conn;
    if (conn == null) return null;
    final status = await conn.getStorageStatus();
    Logger.info('RecordingController: pendant storage status $status');
    return status;
  }

  /// M1: pull the pendant's offloaded backlog (flash pages) over BLE.
  Future<void> startBacklogSync() async {
    backlogSyncing.value = true;
    await _conn?.enableBatchMode();
  }

  /// Return to live streaming.
  Future<void> stopBacklogSync() async {
    _drainBatchPages();
    await _conn?.enableRealTimeMode();
    backlogSyncing.value = false;
  }

  Future<void> disconnect() async {
    _batchDrainTimer?.cancel();
    _batchDrainTimer = null;
    _liveStatsTimer?.cancel();
    _liveStatsTimer = null;
    await _audioSub?.cancel();
    await _flashSub?.cancel();
    _audioSub = null;
    _flashSub = null;
    _flushLiveBurst(); // a burst still waiting for its timer is stored, not lost
    _logLiveStats();
    try {
      await _conn?.disconnect();
    } catch (e) {
      Logger.warning('RecordingController: disconnect error: $e');
    }
    try {
      await _store?.close();
    } catch (e, st) {
      Logger.error('RecordingController: closing the recording store failed: $e\n$st');
    }
    await _transport?.dispose();
    _conn = null;
    _transport = null;
    _frames = null;
    backlogSyncing.value = false;
    status.value = 'idle';
    connectionState.value = DeviceConnectionState.disconnected;
  }

  void dispose() {
    _batchDrainTimer?.cancel();
    _liveStatsTimer?.cancel();
    connectionState.dispose();
    bytesReceived.dispose();
    framesReceived.dispose();
    batteryLevel.dispose();
    backlogSyncing.dispose();
    sessionDir.dispose();
    status.dispose();
  }
}
