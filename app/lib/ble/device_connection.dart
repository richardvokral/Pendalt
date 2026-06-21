// Trimmed base class for the reused Omi BLE layer.
//
// Adapted from BasedHardware/omi (MIT License),
//   app/lib/services/devices/device_connection.dart
// Copyright (c) Based Hardware Contributors. Licensed under MIT.
//
// We keep only the connection-state plumbing + abstract `perform*` surface that
// LimitlessDeviceConnection overrides, and drop Omi's device factory, BtDevice,
// and multi-device machinery. This lets the lifted protocol class compile
// unchanged against our own flutter_blue_plus transport.

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'ble_logging.dart';
import 'ble_types.dart';
import 'device_transport.dart';

class DeviceConnectionException implements Exception {
  String cause;
  DeviceConnectionException(this.cause);
}

abstract class DeviceConnection {
  DeviceTransport transport;
  DateTime? _pongAt;

  DeviceConnectionState _connectionState = DeviceConnectionState.disconnected;

  DeviceConnectionState get status => _connectionState;

  DeviceConnectionState get connectionState => _connectionState;

  @protected
  set connectionState(DeviceConnectionState state) => _connectionState = state;

  Function(String deviceId, DeviceConnectionState state)? _connectionStateChangedCallback;

  DateTime? get pongAt => _pongAt;

  StreamSubscription<DeviceTransportState>? _transportStateSubscription;

  DeviceConnection(this.transport) {
    // Listen to transport state changes
    _transportStateSubscription = transport.connectionStateStream.listen((transportState) {
      final deviceState = _mapTransportStateToDeviceState(transportState);
      if (_connectionState != deviceState) {
        _connectionState = deviceState;
        _connectionStateChangedCallback?.call(transport.deviceId, _connectionState);
      }
    });
  }

  DeviceConnectionState _mapTransportStateToDeviceState(DeviceTransportState transportState) {
    switch (transportState) {
      case DeviceTransportState.connected:
        return DeviceConnectionState.connected;
      case DeviceTransportState.connecting:
        return DeviceConnectionState.connecting;
      case DeviceTransportState.disconnected:
      case DeviceTransportState.disconnecting:
        return DeviceConnectionState.disconnected;
    }
  }

  Future<void> connect({void Function(String deviceId, DeviceConnectionState state)? onConnectionStateChanged}) async {
    if (_connectionState == DeviceConnectionState.connected) {
      throw DeviceConnectionException("Connection already established, please disconnect before start new connection");
    }

    _connectionStateChangedCallback = onConnectionStateChanged;

    try {
      await transport.connect();
      // Bond if the device requires an encrypted link (Limitless does).
      await transport.requestBond();
      await ping();
    } catch (e) {
      throw DeviceConnectionException("Transport connection failed: ${e.toString()}");
    }
  }

  Future<void> disconnect() async {
    _connectionState = DeviceConnectionState.disconnected;
    if (_connectionStateChangedCallback != null) {
      _connectionStateChangedCallback!(transport.deviceId, _connectionState);
      _connectionStateChangedCallback = null;
    }

    await transport.disconnect();
    await _transportStateSubscription?.cancel();
    _transportStateSubscription = null;
  }

  Future<void> unpair() async {}

  Future<void> onNetworkSocketReconnected() async {}

  Future<bool> ping() async {
    try {
      final result = await transport.ping();
      if (result) {
        _pongAt = DateTime.now();
      }
      return result;
    } catch (e) {
      Logger.debug('Transport ping failed: $e');
      return false;
    }
  }

  void read() {}

  void write() {}

  Future<bool> isConnected() async {
    return await transport.isConnected();
  }

  Future<int> retrieveBatteryLevel() async {
    if (await isConnected()) {
      return await performRetrieveBatteryLevel();
    }
    return -1;
  }

  // ---- Device-capability surface implemented by concrete connections ----

  Future<int> performRetrieveBatteryLevel();

  Future<StreamSubscription<List<int>>?> performGetBleBatteryLevelListener({
    void Function(int)? onBatteryLevelChange,
  });

  Future<BleAudioCodec> performGetAudioCodec();

  Future<StreamSubscription?> performGetBleAudioBytesListener({
    required void Function(List<int>) onAudioBytesReceived,
  });

  Future<List<int>> performGetButtonState();

  Future<StreamSubscription?> performGetBleButtonListener({
    required void Function(List<int>) onButtonReceived,
  });

  Future<StreamSubscription?> performGetBleStorageBytesListener({
    required void Function(List<int>) onStorageBytesReceived,
  });

  Future performCameraStartPhotoController();

  Future performCameraStopPhotoController();

  Future<bool> performHasPhotoStreamingCharacteristic();

  Future<StreamSubscription?> performGetImageListener({
    required void Function(OrientedImage orientedImage) onImageReceived,
  });

  Future<StreamSubscription<List<int>>?> performGetAccelListener({
    void Function(int)? onAccelChange,
  });

  Future<int> performGetFeatures();

  Future<void> performSetLedDimRatio(int ratio);

  Future<int?> performGetLedDimRatio();

  Future<void> performSetMicGain(int gain);

  Future<int?> performGetMicGain();
}
