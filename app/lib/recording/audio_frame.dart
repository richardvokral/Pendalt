import 'dart:typed_data';

/// Where a frame came from. Backlog = offloaded after a reconnect.
enum FrameSource { live, backlog }

/// One audio frame (a raw Opus packet) placed on the capture timeline.
///
/// Frames are stored EXACTLY as received (lossless). [timestampMs] is the
/// frame's capture time used to stitch live + backlog into one timeline; it is
/// epoch-ms.
///
/// [id] is the frame's identity for de-duplication, assigned by the producer
/// (see `FrameFactory`): the same audio delivered twice gets the same id, and
/// distinct frames get distinct ids. [sessionId]/[sequence] are metadata only
/// (pendant storage session; position within a flash page). They are NOT an
/// identity: [sequence] restarts at 0 on every flash page.
class AudioFrame {
  final int timestampMs;
  final Uint8List bytes;
  final FrameSource source;
  final String? id;
  final int? sessionId;
  final int? sequence;

  AudioFrame({
    required this.timestampMs,
    required this.bytes,
    required this.source,
    this.id,
    this.sessionId,
    this.sequence,
  });

  AudioFrame copyWith({int? timestampMs, FrameSource? source}) => AudioFrame(
        timestampMs: timestampMs ?? this.timestampMs,
        bytes: bytes,
        source: source ?? this.source,
        id: id,
        sessionId: sessionId,
        sequence: sequence,
      );

  /// Stable identity used to drop exact duplicates (e.g. a flash page the
  /// pendant re-delivers). Uses [id] when the producer assigned one; otherwise
  /// falls back to (timestamp + content hash).
  ///
  /// The fallback is only safe for frames that cannot share a timestamp:
  /// identical silence frames received in the same millisecond would collide,
  /// which is why every frame from the capture path carries an [id].
  String get dedupeKey => id ?? 't$timestampMs:${_contentHash(bytes)}';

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
      'AudioFrame(ts=$timestampMs, ${bytes.length}b, $source, id=$id, session=$sessionId, seq=$sequence)';
}
