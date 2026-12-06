// ============================================================================
// Derived from BasedHardware/omi (MIT License).
// Original: https://github.com/BasedHardware/omi
//   app/lib/services/devices/limitless_connection.dart (_tryParseButtonStatus,
//   _decodeVarint and the button event constants)
// Copyright (c) Based Hardware Contributors. Licensed under MIT.
//
// Omi's parser drops every button event except the double press ("Skip
// SHORT_PRESS - what to do with this?"). This copy makes the same byte checks
// in the same order but returns the event, so the app can record short, long
// and double presses. limitless_connection.dart itself stays verbatim; this
// runs on the same notifications, next to it (see RecordingController).
// ============================================================================

/// A button event the pendant reported over BLE (Omi's event numbers).
enum PendantButtonEvent {
  /// 1: Omi's `_buttonShortPress`. The Limitless app starred a moment with it.
  shortPress(1),

  /// 2: Omi's `_buttonLongPress` ("Limitless uses this to start/stop
  /// recording on device").
  longPress(2),

  /// 3: Omi's `_buttonDoublePress`.
  doublePress(3),

  /// 4: accepted by Omi's parser but not named there; meaning unknown.
  unnamed4(4);

  final int code;
  const PendantButtonEvent(this.code);

  static PendantButtonEvent? ofCode(int code) {
    for (final e in values) {
      if (e.code == code) return e;
    }
    return null;
  }

  String get label => switch (this) {
        shortPress => 'short press',
        longPress => 'long press',
        doublePress => 'double press',
        unnamed4 => 'button event 4',
      };
}

/// The button event in one RX notification, or null if it carries none.
///
/// Omi's checks, in Omi's order: the first `0x22` (the packet's payload
/// field) followed by a length, a payload starting with `0x42` (the button
/// status message) with a length of 2..50, and inside it `0x08` with the event
/// varint (0..4; 0 = not pressed). Anything else is not a button event.
PendantButtonEvent? parseButtonEvent(List<int> data) {
  if (data.length < 10) return null;

  var pos = 0;
  while (pos < data.length - 5) {
    if (data[pos] == 0x22) {
      pos++;
      if (pos >= data.length) return null;

      final (payloadLength, afterLength) = _decodeVarint(data, pos);
      pos = afterLength;

      if (payloadLength < 2 || payloadLength > data.length - pos) return null;

      if (data[pos] != 0x42) return null;

      var innerPos = pos + 1;
      if (innerPos >= data.length) return null;

      final (buttonLength, afterButtonLength) = _decodeVarint(data, innerPos);
      innerPos = afterButtonLength;

      if (buttonLength < 2 || buttonLength > 50 || innerPos + buttonLength > data.length) return null;

      final buttonEnd = innerPos + buttonLength;
      while (innerPos < buttonEnd - 1) {
        if (data[innerPos] == 0x08) {
          innerPos++;
          final (buttonEvent, _) = _decodeVarint(data, innerPos);
          if (buttonEvent < 0 || buttonEvent > 4) return null;
          return PendantButtonEvent.ofCode(buttonEvent); // 0 (not pressed) → null
        }
        innerPos++;
      }
      return null;
    }
    pos++;
  }
  return null;
}

(int value, int next) _decodeVarint(List<int> data, int pos) {
  var result = 0;
  var shift = 0;
  while (pos < data.length) {
    final byte = data[pos];
    pos++;
    result |= (byte & 0x7f) << shift;
    if ((byte & 0x80) == 0) break;
    shift += 7;
  }
  return (result, pos);
}
