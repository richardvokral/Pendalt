// Our own DeviceTransport implementation, backed by flutter_blue_plus.
//
// Omi's concrete transport is native (Pigeon); we re-implement the same small
// contract on flutter_blue_plus so the lifted LimitlessDeviceConnection runs
// unchanged. MTU, connection priority, notify (CCCD) and bonding — which Omi
// does in native code — are handled here. All GATT ops are serialized through a
// single mutex (CLAUDE.md gotcha: Android GATT does one op at a time).

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'ble_logging.dart';
import 'device_transport.dart';

class FlutterBluePlusTransport extends DeviceTransport {
  final BluetoothDevice _device;
  final bool requiresBond;
  final int mtu;

  final StreamController<DeviceTransportState> _stateController =
      StreamController<DeviceTransportState>.broadcast();
  StreamSubscription<BluetoothConnectionState>? _deviceStateSub;

  // Cache of discovered characteristics keyed by "service|characteristic".
  final Map<String, BluetoothCharacteristic> _chars = {};

  // Serializes all GATT operations (connect/discover/read/write/notify).
  Future<void> _opLock = Future<void>.value();

  FlutterBluePlusTransport(String remoteId, {this.requiresBond = false, this.mtu = 512})
      : _device = BluetoothDevice.fromId(remoteId) {
    _deviceStateSub = _device.connectionState.listen((s) {
      _stateController.add(_map(s));
    });
  }

  @override
  String get deviceId => _device.remoteId.str;

  DeviceTransportState _map(BluetoothConnectionState s) {
    switch (s) {
      case BluetoothConnectionState.connected:
        return DeviceTransportState.connected;
      case BluetoothConnectionState.disconnected:
        return DeviceTransportState.disconnected;
    }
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
        Logger.debug('FBP: stopScan before connect failed: $e');
      }
    }

    _stateController.add(DeviceTransportState.connecting);
    await _serialized(() async {
      // mtu: null -> request explicitly below so we can log the negotiated size.
      // flutter_blue_plus 2.x is dual-licensed; personal/nonprofit use only.
      await _device.connect(
        license: License.nonprofit,
        timeout: const Duration(seconds: 35),
        mtu: null,
      );

      if (Platform.isAndroid) {
        try {
          final granted = await _device.requestMtu(mtu);
          Logger.debug('FBP: MTU negotiated = $granted');
        } catch (e) {
          Logger.debug('FBP: requestMtu failed: $e');
        }
        try {
          await _device.requestConnectionPriority(
            connectionPriorityRequest: ConnectionPriority.high,
          );
        } catch (e) {
          Logger.debug('FBP: requestConnectionPriority failed: $e');
        }
      }

      final services = await _device.discoverServices();
      _chars.clear();
      for (final service in services) {
        for (final c in service.characteristics) {
          _chars['${service.uuid.str128}|${c.uuid.str128}'] = c;
        }
      }
      Logger.debug('FBP: discovered ${_chars.length} characteristics on $deviceId');
    });
  }

  @override
  Future<bool> requestBond() async {
    if (!requiresBond || !Platform.isAndroid) return true;
    try {
      final current = await _device.bondState.first;
      if (current == BluetoothBondState.bonded) return true;
    } catch (_) {}
    return _serialized(() async {
      try {
        await _device.createBond();
        Logger.debug('FBP: bond established with $deviceId');
        return true;
      } catch (e) {
        Logger.debug('FBP: createBond failed: $e');
        return false;
      }
    });
  }

  @override
  Future<void> disconnect() async {
    _stateController.add(DeviceTransportState.disconnecting);
    try {
      await _device.disconnect();
    } catch (e) {
      Logger.debug('FBP: disconnect error: $e');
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
          '(discovered ${_chars.length}). Did connect()/discoverServices() run?');
    }
    return c;
  }

  @override
  Stream<List<int>> getCharacteristicStream(String serviceUuid, String characteristicUuid) {
    final c = _charFor(serviceUuid, characteristicUuid);
    // Enabling notify is a GATT op -> serialize it, but expose the value stream now.
    _serialized(() async {
      try {
        await c.setNotifyValue(true);
      } catch (e) {
        Logger.debug('FBP: setNotifyValue failed for $characteristicUuid: $e');
        rethrow;
      }
    });
    return c.onValueReceived;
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
    await _deviceStateSub?.cancel();
    await _stateController.close();
  }
}
