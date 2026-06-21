import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../ble/ble_logging.dart';
import '../ble/ble_types.dart';
import '../ble/flutter_blue_plus_transport.dart';
import '../ble/limitless_connection.dart';
import 'audio_frame.dart';
import 'frame_stitcher.dart';
import 'recording_store.dart';

/// opusFS320 = Opus @16 kHz, 20 ms frames (50 fps). Used to assign per-frame
/// timestamps within a backlog flash page.
const int kOpusFrameMs = 20;

/// Orchestrates M0/M1 capture: connect → handshake (inside the connection) →
/// subscribe to live audio + backlog flash pages → stitch by timestamp → append
/// losslessly to the store. Pure wiring; the testable logic lives in
/// [FrameStitcher]/[ConversationSegmenter].
class RecordingController {
  LimitlessDeviceConnection? _conn;
  FlutterBluePlusTransport? _transport;
  RecordingStore? _store;

  final FrameStitcher stitcher = FrameStitcher();

  StreamSubscription? _audioSub;
  StreamSubscription? _flashSub;

  final ValueNotifier<DeviceConnectionState> connectionState =
      ValueNotifier(DeviceConnectionState.disconnected);
  final ValueNotifier<int> bytesReceived = ValueNotifier(0);
  final ValueNotifier<int> uniqueFrames = ValueNotifier(0);
  final ValueNotifier<int> batteryLevel = ValueNotifier(-1);
  final ValueNotifier<bool> backlogSyncing = ValueNotifier(false);
  final ValueNotifier<String?> sessionDir = ValueNotifier(null);
  final ValueNotifier<String> status = ValueNotifier('idle');

  RecordingSession? get session => _store?.session;

  /// Connect to [deviceId], run the handshake, and start capturing.
  Future<void> connect(String deviceId) async {
    status.value = 'connecting';

    final dir = await getApplicationDocumentsDirectory();
    _store = RecordingStore(dir);
    final session = await _store!.startSession();
    sessionDir.value = session.dir;

    _transport = FlutterBluePlusTransport(deviceId, requiresBond: true);
    _conn = LimitlessDeviceConnection(_transport!);

    await _conn!.connect(onConnectionStateChanged: (id, s) {
      connectionState.value = s;
    });
    connectionState.value = DeviceConnectionState.connected;

    _audioSub = await _conn!.performGetBleAudioBytesListener(
      onAudioBytesReceived: _onLiveFrame,
    );
    _flashSub = _conn!.getFlashPageStream().listen(_onFlashPage);

    try {
      batteryLevel.value = await _conn!.performRetrieveBatteryLevel();
    } catch (e) {
      Logger.debug('battery read failed: $e');
    }

    status.value = 'recording';
  }

  void _onLiveFrame(List<int> bytes) {
    _ingest(AudioFrame(
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      bytes: Uint8List.fromList(bytes),
      source: FrameSource.live,
    ));
  }

  void _onFlashPage(Map<String, dynamic> page) {
    final frames = (page['opus_frames'] as List?)?.cast<List<int>>() ?? const <List<int>>[];
    final baseTs = (page['timestamp_ms'] as int?) ?? DateTime.now().millisecondsSinceEpoch;
    final sid = page['session'] as int?;
    for (var i = 0; i < frames.length; i++) {
      _ingest(AudioFrame(
        timestampMs: baseTs + i * kOpusFrameMs,
        bytes: Uint8List.fromList(frames[i]),
        source: FrameSource.backlog,
        sessionId: sid,
        sequence: i,
      ));
    }
  }

  void _ingest(AudioFrame frame) {
    stitcher.add(frame);
    bytesReceived.value += frame.bytes.length;
    uniqueFrames.value = stitcher.frameCount;
    // Persist losslessly; never silently swallow a write error.
    _store?.append(frame).catchError((Object e) {
      Logger.debug('RecordingStore.append failed: $e');
    });
  }

  /// M1: pull the pendant's offloaded backlog (flash pages) over BLE.
  Future<void> startBacklogSync() async {
    backlogSyncing.value = true;
    await _conn?.enableBatchMode();
  }

  /// Return to live streaming.
  Future<void> stopBacklogSync() async {
    await _conn?.enableRealTimeMode();
    backlogSyncing.value = false;
  }

  Future<void> disconnect() async {
    await _audioSub?.cancel();
    await _flashSub?.cancel();
    _audioSub = null;
    _flashSub = null;
    try {
      await _conn?.disconnect();
    } catch (e) {
      Logger.debug('disconnect error: $e');
    }
    await _store?.close();
    await _transport?.dispose();
    _conn = null;
    _transport = null;
    backlogSyncing.value = false;
    status.value = 'idle';
    connectionState.value = DeviceConnectionState.disconnected;
  }

  void dispose() {
    connectionState.dispose();
    bytesReceived.dispose();
    uniqueFrames.dispose();
    batteryLevel.dispose();
    backlogSyncing.dispose();
    sessionDir.dispose();
    status.dispose();
  }
}
