// Reused from BasedHardware/omi (MIT License).
// Original: https://github.com/BasedHardware/omi
//   app/lib/services/devices/transports/device_transport.dart
// Copyright (c) Based Hardware Contributors. Licensed under MIT.
//
// Kept verbatim: this is the transport contract that LimitlessDeviceConnection
// depends on. Our FlutterBluePlusTransport implements it (Omi's own concrete
// transport is native/Pigeon — see docs/ble-protocol.md).

import 'dart:async';

/// Abstract transport layer for device communication
/// Provides a unified interface for different communication protocols (BLE, WatchConnectivity, etc.)
abstract class DeviceTransport {
  String get deviceId;

  Future<void> connect();
  Future<void> disconnect();
  Future<bool> isConnected();
  Future<bool> ping();

  /// Request bonding for devices that require encrypted links.
  /// Returns true if bonded, false if not needed or failed.
  /// Default: no-op (most devices don't need explicit bonding).
  Future<bool> requestBond() async => true;

  Stream<List<int>> getCharacteristicStream(String serviceUuid, String characteristicUuid);

  Future<List<int>> readCharacteristic(String serviceUuid, String characteristicUuid);
  Future<void> writeCharacteristic(String serviceUuid, String characteristicUuid, List<int> data);

  Stream<DeviceTransportState> get connectionStateStream;

  Future<void> dispose();
}

enum DeviceTransportState { disconnected, connecting, connected, disconnecting }
