// BLE UUID constants for the Limitless Pendant.
//
// Values taken verbatim from BasedHardware/omi (MIT License),
//   app/lib/services/devices/models.dart
// Copyright (c) Based Hardware Contributors. Licensed under MIT.
//
// Golden rule #1 (CLAUDE.md): these were *discovered* from the reused Omi
// source, never guessed. See docs/ble-protocol.md.

/// Limitless proprietary GATT service.
const String limitlessServiceUuid = "632de001-604c-446b-a80f-7963e950f3fb";

/// TX characteristic — phone -> pendant (commands; WRITE).
const String limitlessTxCharUuid = "632de002-604c-446b-a80f-7963e950f3fb";

/// RX characteristic — pendant -> phone (audio + status; NOTIFY).
const String limitlessRxCharUuid = "632de003-604c-446b-a80f-7963e950f3fb";

/// Standard BLE battery service / level characteristic.
const String batteryServiceUuid = '0000180f-0000-1000-8000-00805f9b34fb';
const String batteryLevelCharacteristicUuid = '00002a19-0000-1000-8000-00805f9b34fb';
