// Our own DeviceTransport implementation, backed by flutter_blue_plus.
//
// Omi's concrete transport is native (Pigeon); we re-implement the same small
// contract on flutter_blue_plus so the lifted LimitlessDeviceConnection runs
// unchanged. MTU, connection priority, notify (CCCD) and bonding — which Omi
// does in native code — are handled here. All GATT ops are serialized through a
// single mutex (CLAUDE.md gotcha: Android GATT does one op at a time).
//
// Reconnect (CLAUDE.md: "handle disconnects explicitly, reconnect with
// backoff"): if the link drops while the app wants to be connected, we
// reconnect with exponential backoff (ReconnectSupervisor), redo MTU/priority,
// re-discover services (characteristic handles do not survive a disconnect),
// and only THEN report `connected`. LimitlessDeviceConnection listens for that
// and re-subscribes to RX + re-sends enable-data-stream, so capture continues
// into the same recording session.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'ble_logging.dart';
import 'device_transport.dart';
import 'reconnect_supervisor.dart';

class FlutterBluePlusTransport extends DeviceTransport {
  final BluetoothDevice _device;
  final bool requiresBond;
  final int mtu;

  /// Timeout for the user-initiated connect.
  final Duration connectTimeout;

  /// Timeout for each automatic reconnect attempt (shorter: we retry anyway).
  final Duration reconnectTimeout;

  final StreamController<DeviceTransportState> _stateController =
      StreamController<DeviceTransportState>.broadcast();
  StreamSubscription<BluetoothConnectionState>? _deviceStateSub;

  // Cache of discovered characteristics keyed by "service|characteristic".
  // Rebuilt on every (re)connect.
  final Map<String, BluetoothCharacteristic> _chars = {};

  // Serializes all GATT operations (connect/discover/read/write/notify).
  Future<void> _opLock = Future<void>.value();

  /// True from connect() until disconnect(): losing the link meanwhile
  /// triggers an automatic reconnect.
  bool _wantConnected = false;

  /// True once the current link is fully set up (services discovered).
  bool _linkReady = false;

  late final ReconnectSupervisor _reconnect;

  FlutterBluePlusTransport(
    String remoteId, {
    this.requiresBond = false,
    this.mtu = 512,
    this.connectTimeout = const Duration(seconds: 35),
    this.reconnectTimeout = const Duration(seconds: 15),
    Duration reconnectInitialDelay = const Duration(seconds: 1),
    Duration reconnectMaxDelay = const Duration(seconds: 30),
  }) : _device = BluetoothDevice.fromId(remoteId) {
    _reconnect = ReconnectSupervisor(
      establish: _reconnectAttempt,
      initialDelay: reconnectInitialDelay,
      maxDelay: reconnectMaxDelay,
      onAttemptFailed: (attempt, e, st) =>
          Logger.warning('FBP: reconnect attempt $attempt to $deviceId failed: $e'),
    );
    _deviceStateSub = _device.connectionState.listen(
      _onLinkState,
      onError: (Object e, StackTrace st) =>
          Logger.error('FBP: connectionState stream error for $deviceId: $e\n$st'),
    );
  }

  @override
  String get deviceId => _device.remoteId.str;

  void _emit(DeviceTransportState s) {
    if (!_stateController.isClosed) _stateController.add(s);
  }

  void _onLinkState(BluetoothConnectionState s) {
    if (s == BluetoothConnectionState.connected) {
      // Not reported yet: the link is only usable once _establish() has redone
      // MTU/priority/service discovery. _establish() emits `connected`.
      Logger.debug('FBP: link up to $deviceId');
      return;
    }
    final wasReady = _linkReady;
    _linkReady = false;
    // A failing connect attempt also lands here; its caller handles that.
    if (!wasReady) return;

    if (!_wantConnected) {
      Logger.info('FBP: link to $deviceId closed');
      _emit(DeviceTransportState.disconnected);
      return;
    }
    final reason = _device.disconnectReason;
    Logger.warning('FBP: link to $deviceId LOST '
        '(reason ${reason?.code}: ${reason?.description}); '
        'reconnecting with backoff — recording continues in the same session');
    _emit(DeviceTransportState.disconnected);
    unawaited(_reconnect.start());
  }

  /// Run [action] after any in-flight GATT op completes.
  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _opLock = _opLock.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  @override
  Future<void> connect() async {
    // Stop scanning first — some phones fail to connect while a scan is active.
    if (FlutterBluePlus.isScanningNow) {
      try {
        await FlutterBluePlus.stopScan();
      } catch (e) {
        Logger.warning('FBP: stopScan before connect failed: $e');
      }
    }

    _wantConnected = true;
    _reconnect.stop(); // an explicit connect supersedes any reconnect loop
    _emit(DeviceTransportState.connecting);
    try {
      await _serialized(() => _establish(timeout: connectTimeout));
    } catch (e) {
      _wantConnected = false;
      Logger.error('FBP: connect to $deviceId failed: $e');
      // The link may be up even though setup (e.g. discovery) failed.
      await _closeLink();
      _emit(DeviceTransportState.disconnected);
      rethrow;
    }
  }

  /// One automatic reconnect attempt (called by [_reconnect] after backoff).
  Future<void> _reconnectAttempt(int attempt) async {
    Logger.info('FBP: reconnect attempt $attempt to $deviceId');
    _emit(DeviceTransportState.connecting);
    try {
      await _serialized(() => _establish(timeout: reconnectTimeout));
    } catch (e) {
      _emit(DeviceTransportState.disconnected);
      rethrow; // reported + retried by the supervisor
    }
    if (!_wantConnected) {
      // disconnect() raced this attempt; don't leave a link open.
      Logger.info('FBP: reconnect finished after disconnect was requested; closing link');
      await _closeLink();
      return;
    }
    Logger.info('FBP: reconnected to $deviceId after $attempt attempt(s)');
  }

  /// Full link bring-up: connect → MTU → priority → discover services.
  /// Emits `connected` only when the link is actually usable.
  Future<void> _establish({required Duration timeout}) async {
    // mtu: null -> request explicitly below so we can log the negotiated size.
    // flutter_blue_plus 2.x is dual-licensed; personal/nonprofit use only.
    await _device.connect(license: License.nonprofit, timeout: timeout, mtu: null);

    if (Platform.isAndroid) {
      try {
        final granted = await _device.requestMtu(mtu);
        Logger.info('FBP: MTU negotiated = $granted (requested $mtu)');
      } catch (e) {
        Logger.warning('FBP: requestMtu($mtu) failed: $e');
      }
      try {
        await _device.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.high,
        );
      } catch (e) {
        Logger.warning('FBP: requestConnectionPriority(high) failed: $e');
      }
    }

    final services = await _device.discoverServices();
    _chars.clear();
    final table = StringBuffer('FBP: GATT table of $deviceId:');
    for (final service in services) {
      table.write('\n  service ${service.uuid.str128}');
      for (final c in service.characteristics) {
        _chars['${service.uuid.str128}|${c.uuid.str128}'] = c;
        table.write('\n    char ${c.uuid.str128} ${_props(c.properties)}');
      }
    }
    // Logged on every (re)connect: CLAUDE.md asks for the full table if
    // notifications never fire.
    Logger.info(table.toString());

    _linkReady = true;
    if (_wantConnected) _emit(DeviceTransportState.connected);
  }

  static String _props(CharacteristicProperties p) => [
        if (p.read) 'read',
        if (p.write) 'write',
        if (p.writeWithoutResponse) 'writeNoResp',
        if (p.notify) 'notify',
        if (p.indicate) 'indicate',
      ].join(',');

  @override
  Future<bool> requestBond() async {
    if (!requiresBond || !Platform.isAndroid) return true;
    try {
      final current = await _device.bondState.first;
      Logger.info('FBP: bond state of $deviceId = $current');
      if (current == BluetoothBondState.bonded) return true;
    } catch (e) {
      Logger.warning('FBP: reading bond state of $deviceId failed, will try to bond: $e');
    }
    return _serialized(() async {
      try {
        await _device.createBond();
        Logger.info('FBP: bond established with $deviceId');
        return true;
      } catch (e) {
        Logger.error('FBP: createBond with $deviceId failed: $e');
        return false;
      }
    });
  }

  @override
  Future<void> disconnect() async {
    _wantConnected = false;
    _reconnect.stop();
    _emit(DeviceTransportState.disconnecting);
    await _closeLink();
    _emit(DeviceTransportState.disconnected);
  }

  Future<void> _closeLink() async {
    _linkReady = false;
    try {
      // queue: false -> also cancels a connect attempt that is still pending.
      await _device.disconnect(queue: false);
    } catch (e) {
      Logger.warning('FBP: disconnect error on $deviceId: $e');
    }
    _chars.clear();
  }

  @override
  Future<bool> isConnected() async => _device.isConnected;

  @override
  Future<bool> ping() async => _device.isConnected;

  BluetoothCharacteristic _charFor(String serviceUuid, String characteristicUuid) {
    final key = '${Guid(serviceUuid).str128}|${Guid(characteristicUuid).str128}';
    final c = _chars[key];
    if (c == null) {
      throw StateError('Characteristic $characteristicUuid on service $serviceUuid not found '
          '(discovered ${_chars.length}; link ready: $_linkReady).');
    }
    return c;
  }

  @override
  Stream<List<int>> getCharacteristicStream(String serviceUuid, String characteristicUuid) {
    final c = _charFor(serviceUuid, characteristicUuid);
    // Enabling notify is a GATT op -> serialize it, but expose the value stream
    // now. A failure here means NO audio will arrive, so log it as an error
    // (nobody awaits this future, so rethrowing would only be an unhandled
    // async error).
    unawaited(_serialized(() async {
      try {
        await c.setNotifyValue(true);
        Logger.info('FBP: notifications enabled on $characteristicUuid');
      } catch (e, st) {
        Logger.error('FBP: setNotifyValue(true) FAILED on $characteristicUuid — '
            'no data will arrive from it: $e\n$st');
      }
    }));
    return c.onValueReceived;
  }

  /// Every value this pendant notifies on [characteristicUuid], for passive
  /// listeners next to Omi's own subscription (the button parser). Enables
  /// nothing (Omi's connection does that), costs no GATT op, and keeps
  /// working across reconnects (it follows the device, not a characteristic
  /// handle).
  Stream<List<int>> watchNotifications(String characteristicUuid) {
    final uuid = Guid(characteristicUuid);
    return FlutterBluePlus.events.onCharacteristicReceived
        .where((e) => e.error == null && e.device.remoteId == _device.remoteId)
        .where((e) => e.characteristic.characteristicUuid == uuid)
        .map((e) => e.value);
  }

  @override
  Future<List<int>> readCharacteristic(String serviceUuid, String characteristicUuid) {
    final c = _charFor(serviceUuid, characteristicUuid);
    return _serialized(() => c.read());
  }

  @override
  Future<void> writeCharacteristic(String serviceUuid, String characteristicUuid, List<int> data) {
    final c = _charFor(serviceUuid, characteristicUuid);
    final withoutResponse = c.properties.writeWithoutResponse && !c.properties.write;
    return _serialized(() => c.write(data, withoutResponse: withoutResponse));
  }

  @override
  Stream<DeviceTransportState> get connectionStateStream => _stateController.stream;

  @override
  Future<void> dispose() async {
    _wantConnected = false;
    _reconnect.stop();
    await _deviceStateSub?.cancel();
    await _stateController.close();
  }
}
