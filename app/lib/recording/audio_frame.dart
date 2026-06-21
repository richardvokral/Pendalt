import 'dart:typed_data';

/// Where a frame came from. Backlog = offloaded after a reconnect.
enum FrameSource { live, backlog }

/// One audio frame (a raw Opus packet) placed on the capture timeline.
///
/// Frames are stored EXACTLY as received (lossless). [timestampMs] is the
/// frame's capture time used to stitch live + backlog into one timeline; it is
/// epoch-ms. [sessionId]/[sequence] are device-provided ordering hints when
/// available (from flash pages) and drive de-duplication when present.
class AudioFrame {
  final int timestampMs;
  final Uint8List bytes;
  final FrameSource source;
  final int? sessionId;
  final int? sequence;

  AudioFrame({
    required this.timestampMs,
    required this.bytes,
    required this.source,
    this.sessionId,
    this.sequence,
  });

  AudioFrame copyWith({int? timestampMs, FrameSource? source}) => AudioFrame(
        timestampMs: timestampMs ?? this.timestampMs,
        bytes: bytes,
        source: source ?? this.source,
        sessionId: sessionId,
        sequence: sequence,
      );

  /// Stable identity used to drop exact duplicates (e.g. a backlog frame that
  /// re-delivers something already captured live). Prefers device ordering
  /// (session+sequence); falls back to (timestamp + content hash).
  String get dedupeKey {
    if (sessionId != null && sequence != null) {
      return 's$sessionId:$sequence';
    }
    return 't$timestampMs:${_contentHash(bytes)}';
  }

  static int _contentHash(List<int> data) {
    // FNV-1a 32-bit — cheap, deterministic, good enough for dedupe keys.
    var hash = 0x811c9dc5;
    for (final b in data) {
      hash ^= b & 0xff;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash;
  }

  @override
  String toString() =>
      'AudioFrame(ts=$timestampMs, ${bytes.length}b, $source, session=$sessionId, seq=$sequence)';
}
