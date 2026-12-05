import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

import '../ble/ble_logging.dart';
import 'capture_settings.dart';
import 'foreground_service.dart';
import 'recording_controller.dart';

/// What [PendantLink] is doing.
enum PendantLinkState {
  /// No pendant remembered yet: pick one on the Pendant tab.
  none,
  connecting,
  connected,

  /// The last attempt failed (out of range, Bluetooth off…); trying again soon.
  waiting,

  /// The user disconnected; nothing happens until they connect again.
  off,

  /// Bluetooth permission is missing.
  noPermission,
}

/// The one pendant this phone records from. The first successful connect
/// remembers it; afterwards the app connects to it on start and keeps
/// trying until it answers (the transport itself reconnects after a link
/// drop once connected). Disconnecting stops that until the next connect;
/// forgetting clears it.
class PendantLink {
  final RecordingController controller;
  final CaptureSettings settings;

  /// Waits between failed attempts, growing to the last one.
  final List<Duration> retryDelays;

  final ValueNotifier<PendantLinkState> state = ValueNotifier(PendantLinkState.none);

  /// When the next attempt runs (while [PendantLinkState.waiting]).
  final ValueNotifier<DateTime?> nextAttempt = ValueNotifier(null);

  Timer? _retry;
  int _failures = 0;
  bool _busy = false;

  PendantLink(
    this.controller,
    this.settings, {
    this.retryDelays = const [Duration(seconds: 30), Duration(minutes: 1), Duration(minutes: 2)],
  });

  String? get pendantId => settings.pendantId;
  String? get pendantName => settings.pendantName;

  /// Connect to the remembered pendant, if there is one.
  Future<void> start() async {
    if (settings.pendantId == null) {
      state.value = PendantLinkState.none;
      return;
    }
    await _attempt();
  }

  /// Connect to [id] (picked from a scan) and remember it once connected.
  /// Throws if the connect fails (no retry: the user is watching).
  Future<void> connectTo(String id, String name) async {
    _retry?.cancel();
    if (controller.session != null || state.value == PendantLinkState.connected) await _stopCapture();
    state.value = PendantLinkState.connecting;
    try {
      await ForegroundServiceController.start();
      await controller.connect(id);
    } catch (e) {
      state.value = settings.pendantId == null ? PendantLinkState.none : PendantLinkState.off;
      await ForegroundServiceController.stop();
      rethrow;
    }
    state.value = PendantLinkState.connected;
    _failures = 0;
    if (settings.pendantId != id || settings.pendantName != name) {
      settings.pendantId = id;
      settings.pendantName = name;
      await _saveSettings();
      Logger.info('PendantLink: remembering pendant $name ($id)');
    }
  }

  /// Connect to the remembered pendant now (also after [disconnect]).
  Future<void> reconnect() async {
    _retry?.cancel();
    _failures = 0;
    await _attempt();
  }

  /// Stop recording; don't reconnect until asked.
  Future<void> disconnect() async {
    _retry?.cancel();
    nextAttempt.value = null;
    await _stopCapture();
    state.value = settings.pendantId == null ? PendantLinkState.none : PendantLinkState.off;
  }

  /// Disconnect and forget the pendant.
  Future<void> forget() async {
    await disconnect();
    Logger.info('PendantLink: forgetting pendant ${settings.pendantName} (${settings.pendantId})');
    settings.pendantId = null;
    settings.pendantName = null;
    await _saveSettings();
    state.value = PendantLinkState.none;
  }

  Future<void> _attempt() async {
    final id = settings.pendantId;
    if (id == null || _busy) return;
    _busy = true;
    nextAttempt.value = null;
    try {
      final granted = await [Permission.bluetoothConnect, Permission.bluetoothScan].request();
      if (granted.values.any((s) => !s.isGranted)) {
        Logger.warning('PendantLink: Bluetooth permission missing ($granted); not connecting');
        state.value = PendantLinkState.noPermission;
        return;
      }
      state.value = PendantLinkState.connecting;
      await ForegroundServiceController.start();
      await controller.connect(id);
      state.value = PendantLinkState.connected;
      _failures = 0;
      Logger.info('PendantLink: connected to the remembered pendant ${settings.pendantName} ($id)');
    } catch (e) {
      final delay = retryDelays[_failures < retryDelays.length ? _failures : retryDelays.length - 1];
      _failures++;
      Logger.warning('PendantLink: connecting to ${settings.pendantName} ($id) failed ($e); '
          'trying again in ${delay.inSeconds} s');
      state.value = PendantLinkState.waiting;
      nextAttempt.value = DateTime.now().add(delay);
      _retry?.cancel();
      _retry = Timer(delay, _attempt);
    } finally {
      _busy = false;
    }
  }

  Future<void> _stopCapture() async {
    await controller.disconnect();
    await ForegroundServiceController.stop();
  }

  Future<void> _saveSettings() async {
    try {
      await settings.save();
    } catch (e, st) {
      Logger.error('PendantLink: saving settings failed: $e\n$st');
    }
  }

  void dispose() {
    _retry?.cancel();
    state.dispose();
    nextAttempt.dispose();
  }
}
