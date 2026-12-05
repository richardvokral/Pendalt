import 'dart:typed_data';

import '../ble/ble_logging.dart';
import 'audio_frame.dart';
import 'opus_packet.dart';

/// Flash-page timestamps below this (2020-01-01 UTC) are treated as missing —
/// the same validity threshold Omi's LimitlessDeviceConnection uses. The
/// pendant reports 0 when a page carries no timestamp.
const int kMinValidTimestampMs = 1577836800000;

/// How live audio was delivered since the last [FrameFactory.takeLiveStats]
/// (logged periodically: it is how we learn the pendant's streaming pattern).
class LiveClockStats {
  int bursts = 0;
  int frames = 0;
  int minBurstFrames = 0;
  int maxBurstFrames = 0;

  /// Times the clock jumped forward (gap, lost audio, or the first burst).
  int reanchors = 0;

  /// Largest jump forward at a re-anchor (ms), and the largest lag / lead
  /// absorbed without one (arrival later / earlier than the clock expected).
  int maxReanchorMs = 0;
  int maxLagMs = 0;
  int maxLeadMs = 0;

  @override
  String toString() => bursts == 0
      ? 'no live audio'
      : '$bursts bursts, $frames frames '
          '(${minBurstFrames == maxBurstFrames ? '$minBurstFrames' : '$minBurstFrames-$maxBurstFrames'} per burst, '
          'avg ${(frames / bursts).toStringAsFixed(1)}); '
          'clock: $reanchors re-anchors (largest jump $maxReanchorMs ms), '
          'max lag $maxLagMs ms, max lead $maxLeadMs ms';
}

/// Turns what the BLE layer delivers into [AudioFrame]s, assigning the
/// timestamps and de-duplication identities ([AudioFrame.id]) the stitcher
/// relies on. Pure Dart (no IO/BLE), so it is unit-tested directly.
class FrameFactory {
  /// Distinguishes live streams across app runs / connects so live ids never
  /// collide with ids written to the same session file earlier.
  final int streamEpochMs;

  /// The live clock re-anchors when a burst arrives more than this much later
  /// than the clock expects (a real gap, e.g. a reconnect or backlog download,
  /// or lost audio). Smaller delays are BLE jitter and are absorbed.
  final int maxLiveLagMs;

  int _liveCount = 0;
  int? _clockOriginMs;
  int _clockSamples = 0; // 48 kHz samples since _clockOriginMs
  LiveClockStats _stats = LiveClockStats();

  FrameFactory({required this.streamEpochMs, this.maxLiveLagMs = 1000});

  /// Number of live frames produced so far.
  int get liveCount => _liveCount;

  /// Delivery statistics since the last call; resets them.
  LiveClockStats takeLiveStats() {
    final s = _stats;
    _stats = LiveClockStats();
    return s;
  }

  /// One live frame on its own (see [liveBurst]).
  AudioFrame live(List<int> bytes, {required int receivedAtMs}) =>
      liveBurst([bytes], receivedAtMs: receivedAtMs).single;

  /// Live frames that arrived together, in order.
  ///
  /// The pendant streams live audio in bursts (observed: ~1.5 s, ~70 frames
  /// at once), so arrival time alone would give a whole burst one timestamp.
  /// Instead live audio runs on a continuous clock: each frame starts where the
  /// previous one ended (packet durations from the Opus TOC). The clock is
  /// anchored so a burst ENDS at its arrival time (audio can't arrive before
  /// it was recorded) and jumps forward only when a burst arrives more than
  /// [maxLiveLagMs] late, i.e. there really was a hole. It never moves back,
  /// so live frames never reorder.
  ///
  /// Ids: `L<epoch>:<n>`, unique even for byte-identical frames (silence).
  List<AudioFrame> liveBurst(List<List<int>> packets, {required int receivedAtMs}) {
    if (packets.isEmpty) return const [];
    final samples = [for (final p in packets) opusPacketSamples(p) ?? opusSamplesPer20ms];
    final burstSamples = samples.fold<int>(0, (a, b) => a + b);
    final burstStart = receivedAtMs - opusSamplesToMs(burstSamples);

    final origin = _clockOriginMs;
    final clock = origin == null ? null : origin + opusSamplesToMs(_clockSamples);
    final st = _stats;
    if (clock == null || burstStart - clock > maxLiveLagMs) {
      if (clock != null) {
        final jump = burstStart - clock;
        if (jump > st.maxReanchorMs) st.maxReanchorMs = jump;
        Logger.info('FrameFactory: live audio resumed $jump ms later than the live clock '
            'expected (gap or lost audio); clock re-anchored');
      }
      st.reanchors++;
      _clockOriginMs = burstStart;
      _clockSamples = 0;
    } else {
      final lag = burstStart - clock;
      if (lag > st.maxLagMs) st.maxLagMs = lag;
      if (-lag > st.maxLeadMs) st.maxLeadMs = -lag;
    }

    final n = packets.length;
    st.bursts++;
    st.frames += n;
    if (st.bursts == 1 || n < st.minBurstFrames) st.minBurstFrames = n;
    if (n > st.maxBurstFrames) st.maxBurstFrames = n;

    final originMs = _clockOriginMs!;
    final out = <AudioFrame>[];
    for (var i = 0; i < n; i++) {
      out.add(AudioFrame(
        timestampMs: originMs + opusSamplesToMs(_clockSamples),
        bytes: Uint8List.fromList(packets[i]),
        source: FrameSource.live,
        id: 'L$streamEpochMs:${_liveCount++}',
      ));
      _clockSamples += samples[i];
    }
    return out;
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
