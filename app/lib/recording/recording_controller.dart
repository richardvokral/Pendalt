import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../ble/ble_constants.dart';
import '../ble/ble_logging.dart';
import '../ble/ble_types.dart';
import '../ble/button_events.dart';
import '../ble/flutter_blue_plus_transport.dart';
import '../ble/limitless_connection.dart';
import 'audio_frame.dart';
import 'backlog_offloader.dart';
import 'button_marks.dart';
import 'capture_settings.dart';
import 'frame_factory.dart';
import 'recording_store.dart';

/// Orchestrates M0/M1 capture: connect → handshake (inside the connection) →
/// subscribe to live audio + backlog flash pages → append losslessly to the
/// store. Pure wiring; the testable logic lives in [FrameFactory],
/// [BacklogOffloader], [RecordingStore], `FrameStitcher` and
/// `ConversationSegmenter`.
///
/// Memory: nothing here grows with recording length. Frames go straight to
/// disk; the merged timeline is built from the stored index when needed
/// (`RecordingStore.loadFrames` + `FrameStitcher.stitch`), never kept in RAM
/// for the whole session.
class RecordingController {
  /// How often live-delivery statistics are logged.
  static const Duration liveStatsInterval = Duration(minutes: 1);

  /// How often the pendant's storage status is logged while connected (tells
  /// whether the pendant also stores audio while it streams live).
  static const Duration storageStatusInterval = Duration(minutes: 15);

  /// Wait after a (re)connect before pulling the backlog, so the handshake /
  /// Omi's re-subscribe and enable-data-stream go first.
  static const Duration offloadDelay = Duration(seconds: 5);

  LimitlessDeviceConnection? _conn;
  FlutterBluePlusTransport? _transport;
  RecordingStore? _store;
  FrameFactory? _frames;
  BacklogOffloader? _offloader;
  CaptureSettings? _settings;
  ButtonMarks? _marks;

  StreamSubscription? _audioSub;
  StreamSubscription? _flashSub;
  StreamSubscription<List<int>>? _buttonSub;
  Timer? _liveStatsTimer;
  Timer? _storageStatusTimer;
  Timer? _offloadTimer;

  /// Capture is running (connect() finished); state changes after this are
  /// link drops and reconnects.
  bool _capturing = false;
  bool _linkDropped = false;

  /// Frame writes that failed so far (each one is logged where it happens).
  int _writeFailures = 0;

  /// Next time to check whether the local day changed (midnight rollover).
  int _nextDayCheckMs = 0;

  // Live frames that arrived in the current event-loop turn (one BLE payload
  // = one burst); timestamped together by FrameFactory.liveBurst.
  final List<List<int>> _liveBurst = [];
  int _liveBurstArrivalMs = 0;

  /// When the pendant was last switched from a download back to live.
  int? _backToLiveAtMs;
  Completer<void>? _burstBoundary;

  final ValueNotifier<DeviceConnectionState> connectionState =
      ValueNotifier(DeviceConnectionState.disconnected);
  final ValueNotifier<int> bytesReceived = ValueNotifier(0);
  final ValueNotifier<int> framesReceived = ValueNotifier(0);
  final ValueNotifier<int> batteryLevel = ValueNotifier(-1);

  /// What the backlog offload is doing, or null when it isn't running.
  final ValueNotifier<String?> backlog = ValueNotifier(null);

  /// Pull the backlog after every (re)connect and free saved pages on the
  /// pendant ([CaptureSettings.autoOffload]).
  final ValueNotifier<bool> autoOffload = ValueNotifier(false);
  final ValueNotifier<String?> sessionDir = ValueNotifier(null);
  final ValueNotifier<String> status = ValueNotifier('idle');

  /// Pages the pendant holds but never sends, so nothing after them can be
  /// freed ([ResumeGap]); null when there are none (or none seen yet).
  final ValueNotifier<ResumeGap?> resumeGap = ValueNotifier(null);

  /// The gap the person agreed to free (the Pendant tab), until it is freed;
  /// handed to the offloader of every connect.
  ResumeGap? _approvedGap;

  /// The pendant's last button press, and how many came today (Pendant tab).
  final ValueNotifier<ButtonMark?> lastButton = ValueNotifier(null);
  final ValueNotifier<int> buttonPressesToday = ValueNotifier(0);
  String? _pressDay;

  RecordingSession? get session => _store?.session;

  /// Load the saved settings ([settings] if the app already has them) and
  /// today's button presses. Call once before [connect].
  Future<void> init({CaptureSettings? settings, Directory? docs}) async {
    final dir = docs ?? await getApplicationDocumentsDirectory();
    _settings = settings ?? await CaptureSettings.load(dir);
    autoOffload.value = _settings!.autoOffload;
    Logger.info('RecordingController: auto-offload ${autoOffload.value ? 'on' : 'off'}');
    final marks = ButtonMarks(dir);
    _marks = marks;
    try {
      final today = RecordingStore.dayId(DateTime.now());
      final pressed = await marks.forDay(today);
      _pressDay = today;
      buttonPressesToday.value = pressed.length;
      lastButton.value = pressed.isEmpty ? null : pressed.last;
    } catch (e, st) {
      Logger.warning('RecordingController: reading today\'s button presses failed: $e\n$st');
    }
  }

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
      _nextDayCheckMs = _startOfNextDayMs(DateTime.now());
      _frames = FrameFactory(streamEpochMs: DateTime.now().millisecondsSinceEpoch);

      _transport = FlutterBluePlusTransport(deviceId, requiresBond: true);
      _buttonSub = _transport!.watchNotifications(limitlessRxCharUuid).listen(
            _onRxForButton,
            onError: (Object e, StackTrace st) =>
                Logger.warning('RecordingController: watching for button presses failed: $e\n$st'),
          );
      final conn = LimitlessDeviceConnection(_transport!);
      _conn = conn;
      _offloader = BacklogOffloader(
        pendant: _LimitlessBacklog(conn, _liveBurstBoundary, _markBackToLive),
        flushAndCountWriteFailures: _flushAndCountWriteFailures,
        freePages: autoOffload.value,
        onProgress: (p) => backlog.value = p,
        onResumeGap: _onResumeGap,
        approvedGap: _approvedGap,
      );

      await conn.connect(onConnectionStateChanged: _onConnectionStateChanged);
      connectionState.value = DeviceConnectionState.connected;

      _audioSub = await conn.performGetBleAudioBytesListener(
        onAudioBytesReceived: _onLiveFrame,
      );
      if (_audioSub == null) {
        throw StateError('Audio listener unavailable: device not initialized');
      }
      _flashSub = conn.getFlashPageStream().listen(_onFlashPage);
      _liveStatsTimer = Timer.periodic(liveStatsInterval, (_) => _logLiveStats());
      _storageStatusTimer = Timer.periodic(storageStatusInterval, (_) => _logStorageStatus());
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

    _capturing = true;
    status.value = 'recording';
    if (autoOffload.value) _scheduleOffload('connect');
  }

  void _onConnectionStateChanged(String id, DeviceConnectionState s) {
    Logger.info('RecordingController: $id is now ${s.name}');
    connectionState.value = s;
    if (!_capturing) return;
    if (s == DeviceConnectionState.disconnected) {
      _linkDropped = true;
      _offloadTimer?.cancel();
      _offloader?.linkLost();
    } else if (s == DeviceConnectionState.connected && _linkDropped) {
      _linkDropped = false;
      _onReconnected();
    }
  }

  /// The link came back (same session, same file). Pull what the pendant
  /// stored while we were away, if auto-offload is on.
  void _onReconnected() {
    Logger.info('RecordingController: reconnected; recording continues in ${session?.id}');
    _offloadTimer?.cancel();
    _offloadTimer = Timer(offloadDelay, () async {
      final conn = _conn;
      final offloader = _offloader;
      if (conn == null || offloader == null) return;
      if (offloader.interruptedByLinkLoss) {
        // The link dropped mid-download: make sure the pendant streams live
        // again even if no new download starts.
        Logger.info('RecordingController: a backlog download was cut by the link loss; '
            'switching the pendant back to live');
        await _liveBurstBoundary();
        await conn.enableRealTimeMode();
        _markBackToLive();
      }
      if (autoOffload.value) await offloader.offload(reason: 'reconnect');
    });
  }

  void _scheduleOffload(String reason) {
    _offloadTimer?.cancel();
    _offloadTimer = Timer(offloadDelay, () => _offloader?.offload(reason: reason));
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
    final sinceSwitch = _backToLiveAtMs == null ? null : _liveBurstArrivalMs - _backToLiveAtMs!;
    if (sinceSwitch != null && sinceSwitch < 5000) {
      // Omi's connection treats a page that completes after the switch as a
      // live payload. If this is one, it is backlog stamped with the arrival
      // time (ble-protocol.md, open question 8). Stored as received.
      Logger.warning('RecordingController: live payload of ${packets.length} frames arrived $sinceSwitch ms '
          'after switching back from a download; it may be a backlog page still in flight, stored as live');
    }
    factory.liveBurst(packets, receivedAtMs: _liveBurstArrivalMs).forEach(_ingest);
    final boundary = _burstBoundary;
    _burstBoundary = null;
    boundary?.complete();
  }

  /// Completes right after the next live payload has been fully received (or
  /// after 3 s without live audio). Omi's mode switches clear its fragment
  /// buffer, which would drop a live payload still being reassembled, so
  /// switches wait for this: payloads arrive about every 1.5 s, all at once.
  void _markBackToLive() => _backToLiveAtMs = DateTime.now().millisecondsSinceEpoch;

  Future<void> _liveBurstBoundary() =>
      (_burstBoundary ??= Completer<void>()).future.timeout(const Duration(seconds: 3), onTimeout: () {});

  /// Minutes in a row without live audio (logged at the start of a quiet
  /// stretch and then every 15 minutes, not every minute).
  int _quietMinutes = 0;

  void _logLiveStats() {
    final stats = _frames?.takeLiveStats();
    if (stats == null || connectionState.value != DeviceConnectionState.connected) return;
    if (stats.bursts == 0) {
      if (_quietMinutes++ % 15 == 0) {
        Logger.info('RecordingController: live delivery: no live audio'
            '${_quietMinutes > 1 ? ' for ${_quietMinutes - 1} minutes' : ' in the last minute'}');
      }
      return;
    }
    _quietMinutes = 0;
    Logger.info('RecordingController: live delivery, last minute: $stats');
  }

  void _logStorageStatus() {
    if (_offloader?.isRunning ?? true) return; // the offload logs it
    // Asking a pendant that is away only logs a "not connected" error.
    if (connectionState.value != DeviceConnectionState.connected) return;
    pendantStorageStatus().catchError((Object e, StackTrace st) {
      Logger.warning('RecordingController: periodic storage status failed: $e');
      return null;
    });
  }

  void _onFlashPage(Map<String, dynamic> page) {
    final frames = FrameFactory.fromFlashPage(
      page,
      receivedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    frames.forEach(_ingest);
    // After the frames are queued for writing: the offloader frees a page
    // only once a later flush has completed.
    final ts = page['timestamp_ms'];
    _offloader?.onPage(page['index'] as int?,
        timestampMs: ts is int && ts >= kMinValidTimestampMs ? ts : null);
  }

  /// Button presses come on the same RX notifications as audio. Omi's
  /// connection keeps only double presses, so they are read here as well
  /// ([parseButtonEvent]), logged and kept as marks ([ButtonMarks]).
  void _onRxForButton(List<int> data) {
    final PendantButtonEvent? event;
    try {
      event = parseButtonEvent(data);
    } catch (e, st) {
      Logger.warning('RecordingController: reading a button event from ${data.length} bytes failed: $e\n$st');
      return;
    }
    if (event == null) return;
    final mark = ButtonMark(DateTime.now().millisecondsSinceEpoch, event);
    final bytes = data.take(40).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    Logger.info('PendantButton: ${event.label} (notification: $bytes${data.length > 40 ? ' …' : ''})');
    final day = RecordingStore.dayId(DateTime.fromMillisecondsSinceEpoch(mark.atMs));
    if (day != _pressDay) {
      _pressDay = day;
      buttonPressesToday.value = 0;
    }
    buttonPressesToday.value++;
    lastButton.value = mark;
    final marks = _marks;
    if (marks == null) {
      Logger.error('RecordingController: init() did not run; button press not saved: $mark');
      return;
    }
    marks.add(mark).catchError((Object e, StackTrace st) {
      Logger.error('RecordingController: saving the button press ($mark) failed: $e\n$st');
    });
  }

  void _onResumeGap(ResumeGap? gap) {
    resumeGap.value = gap;
    // Gone: freed, or the pendant's numbering changed (the offloader drops
    // the approval then too).
    if (gap == null) _approvedGap = _offloader?.approvedGap;
  }

  /// "Free these pages" (Pendant tab, after a confirmation): free [gap], the
  /// pages the pendant holds but never sends, and the saved pages after them.
  /// The phone does not have the audio in [gap]; it is deleted on the pendant.
  Future<void> freeResumeGap(ResumeGap gap) async {
    Logger.warning('RecordingController: Free pages button: approved freeing $gap '
        '(audio the phone does not have; the pendant never sends it)');
    _approvedGap = gap;
    final offloader = _offloader;
    if (offloader == null) {
      Logger.warning('RecordingController: not connected; the pages are freed after the next connect');
      return;
    }
    offloader.approvedGap = gap;
    _offloadTimer?.cancel();
    await offloader.offload(reason: 'Free pages button', manual: true);
  }

  void _ingest(AudioFrame frame) {
    bytesReceived.value += frame.bytes.length;
    framesReceived.value += 1;
    final store = _store;
    if (store == null) {
      _writeFailures++;
      Logger.error('RecordingController: frame arrived after the store closed; not stored: $frame');
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs >= _nextDayCheckMs) _rollOverToToday(store, DateTime.fromMillisecondsSinceEpoch(nowMs));
    // Persist losslessly; never silently swallow a write error.
    store.append(frame).catchError((Object e, StackTrace st) {
      _writeFailures++;
      Logger.error('RecordingController: RecordingStore.append FAILED for $frame: $e\n$st');
      status.value = 'WRITE ERROR: $e';
    });
  }

  /// One file per local day of arrival: the first frame after midnight starts
  /// the new day's session. Frames before it stay in the old day, in order.
  void _rollOverToToday(RecordingStore store, DateTime now) {
    _nextDayCheckMs = _startOfNextDayMs(now);
    final today = RecordingStore.dayId(now);
    if (store.session == null || store.session!.id == today) return;
    store.rollTo(today).then((s) {
      sessionDir.value = s.dir;
    }, onError: (Object e, StackTrace st) {
      Logger.error('RecordingController: rollover to $today failed, still recording into '
          '${store.session?.id}; retrying in a minute: $e\n$st');
      _nextDayCheckMs = DateTime.now().millisecondsSinceEpoch + 60000;
    });
  }

  static int _startOfNextDayMs(DateTime t) => DateTime(t.year, t.month, t.day + 1).millisecondsSinceEpoch;

  Future<int> _flushAndCountWriteFailures() async {
    final store = _store;
    if (store == null) throw StateError('the recording store is closed');
    await store.flush();
    return _writeFailures;
  }

  /// The pendant's flash storage (oldest/newest page, free/total pages,
  /// current storage session), or null if not connected / no answer. Shows
  /// whether a backlog is waiting before pulling it.
  Future<Map<String, int>?> pendantStorageStatus() async {
    final conn = _conn;
    if (conn == null) return null;
    final status = await conn.getStorageStatus();
    Logger.info('RecordingController: pendant storage: ${BacklogOffloader.describeStatus(status)}');
    return status;
  }

  /// "Pull backlog": download the pendant's stored pages now, then return to
  /// live. Frees saved pages only if auto-offload is on.
  Future<void> startBacklogSync() async {
    final offloader = _offloader;
    if (offloader == null) {
      Logger.warning('RecordingController: Pull backlog: not connected');
      return;
    }
    _offloadTimer?.cancel();
    await offloader.offload(reason: 'Pull backlog button', manual: true);
  }

  /// "Live mode": stop a running download and return to live streaming.
  Future<void> stopBacklogSync() async {
    final offloader = _offloader;
    _offloadTimer?.cancel();
    if (offloader != null && offloader.isRunning) {
      offloader.cancel();
      return; // the offloader switches back to live at its next tick
    }
    final conn = _conn;
    if (conn != null && conn.isBatchMode) {
      await conn.enableRealTimeMode();
      _markBackToLive();
    }
  }

  Future<void> setAutoOffload(bool on) async {
    autoOffload.value = on;
    _offloader?.freePages = on;
    Logger.info('RecordingController: auto-offload switched ${on ? 'on' : 'off'}');
    final settings = _settings;
    if (settings != null) {
      settings.autoOffload = on;
      try {
        await settings.save();
      } catch (e, st) {
        Logger.error('RecordingController: saving settings failed: $e\n$st');
      }
    }
    if (on && _capturing && connectionState.value == DeviceConnectionState.connected) {
      _scheduleOffload('auto-offload switched on');
    }
  }

  Future<void> disconnect() async {
    _capturing = false;
    _linkDropped = false;
    _liveStatsTimer?.cancel();
    _liveStatsTimer = null;
    _storageStatusTimer?.cancel();
    _storageStatusTimer = null;
    _offloadTimer?.cancel();
    _offloadTimer = null;
    _offloader?.dispose();
    _offloader = null;
    await _audioSub?.cancel();
    await _flashSub?.cancel();
    await _buttonSub?.cancel();
    _audioSub = null;
    _flashSub = null;
    _buttonSub = null;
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
    _store = null;
    _frames = null;
    backlog.value = null;
    status.value = 'idle';
    connectionState.value = DeviceConnectionState.disconnected;
  }

  void dispose() {
    _liveStatsTimer?.cancel();
    _storageStatusTimer?.cancel();
    _offloadTimer?.cancel();
    _offloader?.dispose();
    connectionState.dispose();
    bytesReceived.dispose();
    framesReceived.dispose();
    batteryLevel.dispose();
    backlog.dispose();
    autoOffload.dispose();
    sessionDir.dispose();
    status.dispose();
    resumeGap.dispose();
    lastButton.dispose();
    buttonPressesToday.dispose();
  }
}

/// [BacklogPendant] over Omi's verbatim `LimitlessDeviceConnection`.
class _LimitlessBacklog implements BacklogPendant {
  final LimitlessDeviceConnection conn;
  final Future<void> Function() liveBurstBoundary;
  final void Function() onBackToLive;
  _LimitlessBacklog(this.conn, this.liveBurstBoundary, this.onBackToLive);

  @override
  Future<Map<String, int>?> storageStatus() => conn.getStorageStatus();

  @override
  Future<bool> startDownload() async {
    // Switch between live payloads, not in the middle of one.
    await liveBurstBoundary();
    await conn.enableBatchMode();
    return conn.isBatchMode;
  }

  @override
  Future<void> stopDownload() async {
    await conn.enableRealTimeMode();
    onBackToLive();
  }

  /// Omi's class also keeps every page it delivered in a list until its
  /// consumer calls `extractFramesWithSessionInfo()`. Those pages were
  /// delivered on the page stream (and written) before this runs, so the
  /// returned frames are discarded. Batch mode only: in real-time mode the
  /// same method consumes a different buffer (ble-protocol.md, open question 6).
  @override
  void releaseDownloadedPages() {
    if (!conn.isBatchMode) return;
    final drained = conn.extractFramesWithSessionInfo();
    if (drained == null) return;
    Logger.debug('RecordingController: released ${(drained['opus_frames'] as List).length} '
        'already-stored backlog frames from memory (max page index ${drained['max_index']})');
  }

  @override
  Future<void> acknowledge(int upToIndex) async {
    Logger.info('RecordingController: pages up to $upToIndex are saved; telling the pendant (ACK)');
    await conn.acknowledgeProcessedData(upToIndex);
  }
}
