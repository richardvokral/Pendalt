// Minimal type shims for the reused Omi BLE layer.
//
// The lifted LimitlessDeviceConnection (BasedHardware/omi, MIT) references a few
// Omi app types. We provide trimmed local definitions so the proven protocol
// code compiles unchanged, without pulling in Omi's full app.

import 'dart:typed_data';

/// Connection state surfaced to callers (maps from DeviceTransportState).
enum DeviceConnectionState { connected, connecting, disconnected }

/// Audio codec reported by the device. The Limitless pendant uses [opusFS320]
/// (Opus, 16 kHz mono). We keep a few common variants for completeness.
enum BleAudioCodec { pcm16, pcm8, opus, opusFS320, mulaw16, mulaw8, unknown }

extension BleAudioCodecInfo on BleAudioCodec {
  /// PCM sample rate the codec decodes to, in Hz.
  int get sampleRate {
    switch (this) {
      case BleAudioCodec.opusFS320:
      case BleAudioCodec.opus:
      case BleAudioCodec.pcm16:
      case BleAudioCodec.mulaw16:
        return 16000;
      case BleAudioCodec.pcm8:
      case BleAudioCodec.mulaw8:
        return 8000;
      case BleAudioCodec.unknown:
        return 16000;
    }
  }

  int get channels => 1;

  bool get isOpus => this == BleAudioCodec.opus || this == BleAudioCodec.opusFS320;
}

/// Feature flag bitset (only [ledDimming] is referenced by the Limitless port).
class OmiFeatures {
  static const int ledDimming = 1 << 0;
}

/// Image orientation (camera devices only; unused by the Limitless audio path).
enum ImageOrientation { up, right, down, left }

/// A captured image with orientation (camera devices only; unused for audio).
class OrientedImage {
  final Uint8List imageBytes;
  final ImageOrientation orientation;

  OrientedImage({required this.imageBytes, required this.orientation});
}
