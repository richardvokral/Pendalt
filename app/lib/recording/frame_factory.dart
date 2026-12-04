import 'dart:typed_data';

import '../ble/ble_logging.dart';
import 'audio_frame.dart';
import 'opus_packet.dart';

/// Flash-page timestamps below this (2020-01-01 UTC) are treated as missing —
/// the same validity threshold Omi's LimitlessDeviceConnection uses. The
/// pendant reports 0 when a page carries no timestamp.
const int kMinValidTimestampMs = 1577836800000;

/// Turns what the BLE layer delivers into [AudioFrame]s, assigning the
/// timestamps and de-duplication identities ([AudioFrame.id]) the stitcher
/// relies on. Pure Dart (no IO/BLE), so it is unit-tested directly.
class FrameFactory {
  /// Distinguishes live streams across app runs / connects so live ids never
  /// collide with ids written to the same session file earlier.
  final int streamEpochMs;
  int _liveCount = 0;

  FrameFactory({required this.streamEpochMs});

  /// Number of live frames produced so far.
  int get liveCount => _liveCount;

  /// A live frame. Every live notification frame is distinct audio, so each
  /// gets a unique id (`L<epoch>:<n>`), even when two frames are byte-identical
  /// (e.g. silence) and arrive in the same millisecond.
  ///
  /// Timestamp = phone arrival time (open question #2 in docs/ble-protocol.md).
  AudioFrame live(List<int> bytes, {required int receivedAtMs}) {
    final n = _liveCount++;
    return AudioFrame(
      timestampMs: receivedAtMs,
      bytes: Uint8List.fromList(bytes),
      source: FrameSource.live,
      id: 'L$streamEpochMs:$n',
    );
  }

  /// Frames of one backlog flash page, as emitted by
  /// `LimitlessDeviceConnection.getFlashPageStream()`.
  ///
  /// * Timestamp: page timestamp + the duration of the packets before it in
  ///   the page (from each packet's Opus TOC byte; 20 ms if unparseable). A
  ///   missing/invalid page timestamp falls back to [receivedAtMs] (logged)
  ///   instead of landing in 1970.
  /// * Identity: every identifier the pendant sent for the page (storage
  ///   session, seq, index, raw timestamp) + the frame's position in the page.
  ///   A re-delivered page reproduces the same ids (deduped); two different
  ///   pages never share ids. The raw timestamp is included because the exact
  ///   semantics of seq/index are not yet confirmed on-device.
  static List<AudioFrame> fromFlashPage(
    Map<String, dynamic> page, {
    required int receivedAtMs,
  }) {
    final frames = (page['opus_frames'] as List?)?.cast<List<int>>() ?? const <List<int>>[];
    if (frames.isEmpty) return const [];

    final rawTs = page['timestamp_ms'] as int?;
    final session = page['session'] as int?;
    final seq = page['seq'] as int?;
    final index = page['index'] as int?;

    final validTs = rawTs != null && rawTs >= kMinValidTimestampMs;
    if (!validTs) {
      Logger.warning('FrameFactory: flash page has no valid timestamp '
          '(raw=$rawTs, session=$session, seq=$seq, index=$index, '
          'frames=${frames.length}); placing it at arrival time $receivedAtMs');
    }
    final baseTs = validTs ? rawTs : receivedAtMs;
    final pageKey = 'B${session ?? '-'}:${seq ?? '-'}:${index ?? '-'}:${rawTs ?? '-'}';

    final out = <AudioFrame>[];
    var samples = 0; // 48 kHz samples before frame i (exact for 2.5 ms frames)
    for (var i = 0; i < frames.length; i++) {
      out.add(AudioFrame(
        timestampMs: baseTs + opusSamplesToMs(samples),
        bytes: Uint8List.fromList(frames[i]),
        source: FrameSource.backlog,
        id: '$pageKey:$i',
        sessionId: session,
        sequence: i,
      ));
      samples += opusPacketSamples(frames[i]) ?? opusSamplesPer20ms;
    }
    return out;
  }
}
