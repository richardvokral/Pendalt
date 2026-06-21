import 'audio_frame.dart';

/// Merges live and backlog frames into ONE continuous, timestamp-ordered
/// timeline — the core of this app and the fix for Omi's per-reconnect
/// fragmentation (CLAUDE.md golden rule #3: reconnect ≠ new conversation).
///
/// Properties guaranteed:
///  * Frames are ordered by capture timestamp, regardless of arrival order, so
///    out-of-order backlog is placed where it belongs in time.
///  * Exact duplicates (same [AudioFrame.dedupeKey]) are dropped, keeping the
///    first one added (so a live frame wins over a later backlog re-delivery).
///  * A reconnect never starts a new timeline; backlog simply fills the gap.
///
/// This class is pure Dart (no IO/BLE) so it is fully unit-testable with
/// synthetic frames.
class FrameStitcher {
  // Insertion-ordered map: key -> frame. Preserves first-added on duplicates.
  final Map<String, AudioFrame> _byKey = <String, AudioFrame>{};
  // Insertion index per key, used as the final deterministic tie-breaker.
  final Map<String, int> _order = <String, int>{};
  int _counter = 0;

  /// Add a single live frame.
  void addLive(AudioFrame frame) => add(frame);

  /// Add a batch of backlog (offloaded) frames.
  void addBacklog(Iterable<AudioFrame> frames) => frames.forEach(add);

  /// Add any frame; duplicates (by [AudioFrame.dedupeKey]) are ignored.
  void add(AudioFrame frame) {
    final key = frame.dedupeKey;
    if (_byKey.containsKey(key)) return;
    _byKey[key] = frame;
    _order[key] = _counter++;
  }

  /// Number of unique frames currently on the timeline.
  int get frameCount => _byKey.length;

  bool get isEmpty => _byKey.isEmpty;

  /// The merged timeline, ordered by (timestamp, sequence, insertion order).
  List<AudioFrame> get timeline {
    final keys = _byKey.keys.toList();
    keys.sort((a, b) => _compare(a, b));
    return [for (final k in keys) _byKey[k]!];
  }

  int _compare(String ka, String kb) {
    final a = _byKey[ka]!;
    final b = _byKey[kb]!;
    final byTs = a.timestampMs.compareTo(b.timestampMs);
    if (byTs != 0) return byTs;
    final sa = a.sequence ?? -1;
    final sb = b.sequence ?? -1;
    final bySeq = sa.compareTo(sb);
    if (bySeq != 0) return bySeq;
    return _order[ka]!.compareTo(_order[kb]!);
  }

  /// Convenience: stitch a one-shot collection of frames into an ordered,
  /// de-duplicated timeline.
  static List<AudioFrame> stitch(Iterable<AudioFrame> frames) {
    final s = FrameStitcher();
    for (final f in frames) {
      s.add(f);
    }
    return s.timeline;
  }
}
