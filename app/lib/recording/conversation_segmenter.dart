import 'audio_frame.dart';

/// A contiguous run of frames treated as one "conversation".
class ConversationSegment {
  final int startMs;
  final int endMs;
  final List<AudioFrame> frames;

  ConversationSegment({required this.startMs, required this.endMs, required this.frames});

  Duration get duration => Duration(milliseconds: endMs - startMs);

  @override
  String toString() =>
      'ConversationSegment(start=$startMs, end=$endMs, frames=${frames.length})';
}

/// Splits a merged timeline into conversations on real silence/time gaps.
///
/// Applied OVER the already-stitched timeline, so it never splits on a BLE
/// reconnect — only on genuine gaps. Thresholds are configurable (CLAUDE.md:
/// don't hardcode; don't split on reconnect).
class ConversationSegmenter {
  /// A gap strictly greater than this between consecutive frames starts a new
  /// conversation.
  final Duration silenceGap;

  /// Optional: segments shorter than this are merged into the previous segment
  /// (avoids tiny fragments). Null = keep all segments.
  final Duration? minDuration;

  const ConversationSegmenter({
    this.silenceGap = const Duration(seconds: 30),
    this.minDuration,
  });

  /// [timeline] must be timestamp-ordered (e.g. `FrameStitcher.timeline`).
  List<ConversationSegment> segment(List<AudioFrame> timeline) {
    if (timeline.isEmpty) return const [];

    final gapMs = silenceGap.inMilliseconds;
    final raw = <ConversationSegment>[];
    var startIdx = 0;

    for (var i = 1; i < timeline.length; i++) {
      final gap = timeline[i].timestampMs - timeline[i - 1].timestampMs;
      if (gap > gapMs) {
        raw.add(_make(timeline, startIdx, i));
        startIdx = i;
      }
    }
    raw.add(_make(timeline, startIdx, timeline.length));

    if (minDuration == null) return raw;
    return _mergeShort(raw, minDuration!.inMilliseconds);
  }

  ConversationSegment _make(List<AudioFrame> timeline, int start, int end) {
    final frames = timeline.sublist(start, end);
    return ConversationSegment(
      startMs: frames.first.timestampMs,
      endMs: frames.last.timestampMs,
      frames: frames,
    );
  }

  List<ConversationSegment> _mergeShort(List<ConversationSegment> segments, int minMs) {
    final out = <ConversationSegment>[];
    for (final seg in segments) {
      if (out.isNotEmpty && (seg.endMs - seg.startMs) < minMs) {
        final prev = out.removeLast();
        out.add(ConversationSegment(
          startMs: prev.startMs,
          endMs: seg.endMs,
          frames: [...prev.frames, ...seg.frames],
        ));
      } else {
        out.add(seg);
      }
    }
    return out;
  }
}
