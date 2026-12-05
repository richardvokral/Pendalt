import 'dart:io';

import 'package:path/path.dart' as p;

import '../ble/ble_logging.dart';
import 'audio_frame.dart';
import 'conversation_segmenter.dart';
import 'frame_stitcher.dart';
import 'ogg_opus_writer.dart';
import 'opus_packet.dart';
import 'recording_store.dart';

/// A stretch of the merged timeline with no audio.
class TimelineGap {
  /// Where the audio before the gap ends (epoch ms).
  final int startMs;
  final int lengthMs;
  final FrameSource before;
  final FrameSource after;

  const TimelineGap({required this.startMs, required this.lengthMs, required this.before, required this.after});

  @override
  String toString() => 'TimelineGap(at=$startMs, ${lengthMs}ms, ${before.name}→${after.name})';
}

/// Continuity of a merged (stitched) timeline. Pure: computed from frames
/// only, so the M1 "not fragmented" check is unit-tested with synthetic data.
class ContinuityStats {
  final int frames;
  final int liveFrames;
  final int backlogFrames;

  /// Frames whose bytes are not a valid Opus packet (TOC check). They stay in
  /// `audio.bin` untouched but cannot be put in the exported audio.
  final int invalidPackets;

  /// Total audio duration (sum of packet durations).
  final int audioMs;
  final int? firstMs;

  /// End of the last frame's audio.
  final int? endMs;

  /// Gaps longer than the threshold, in time order (the first
  /// `maxListedGaps`; [gapCount] and [totalGapMs] cover all of them).
  final List<TimelineGap> gaps;
  final int gapCount;
  final int totalGapMs;

  /// Backlog frames whose time is already covered by live audio — the same
  /// moment captured twice (docs/ble-protocol.md open question 2). Exported
  /// as-is, they interleave with the live audio and sound garbled.
  final int backlogInsideLive;
  final int backlogInsideLiveMs;

  final int gapThresholdMs;

  const ContinuityStats({
    required this.frames,
    required this.liveFrames,
    required this.backlogFrames,
    required this.invalidPackets,
    required this.audioMs,
    required this.firstMs,
    required this.endMs,
    required this.gaps,
    required this.gapCount,
    required this.totalGapMs,
    required this.backlogInsideLive,
    required this.backlogInsideLiveMs,
    required this.gapThresholdMs,
  });

  /// Wall-clock time from the first frame to the end of the last.
  int get spanMs => firstMs == null ? 0 : endMs! - firstMs!;

  /// Audio minus the time it should fill (span minus gaps). About 0 when the
  /// stream is intact. Negative: audio missing inside continuous stretches
  /// (dropped frames, each hole under the gap threshold). Positive: more audio
  /// than time (overlapping or duplicated audio).
  int get unaccountedMs => audioMs - (spanMs - totalGapMs);

  /// [timeline] must be stitched (timestamp-ordered, de-duplicated).
  ///
  /// [liveJitterMs]: live timestamps are phone arrival times and BLE delivers
  /// frames in bursts, so live frames closer than this count as one continuous
  /// stretch for the backlog-overlap check. Kept well below a reconnect
  /// (≥ 1 s), so backlog that fills a reconnect hole is never flagged.
  static ContinuityStats of(
    List<AudioFrame> timeline, {
    int gapThresholdMs = 1000,
    int liveJitterMs = 250,
    int maxListedGaps = 20,
  }) {
    var live = 0;
    var backlog = 0;
    var invalid = 0;
    var audioSamples = 0;
    final gaps = <TimelineGap>[];
    var gapCount = 0;
    var totalGap = 0;
    int? prevEnd;
    FrameSource? prevSource;
    // Live coverage as merged [start, end) intervals, for the overlap check.
    final liveStarts = <int>[];
    final liveEnds = <int>[];

    for (final f in timeline) {
      final samples = opusPacketSamples(f.bytes);
      if (samples == null) invalid++;
      final s = samples ?? opusSamplesPer20ms;
      audioSamples += s;
      final end = f.timestampMs + opusSamplesToMs(s);
      if (f.source == FrameSource.live) {
        live++;
        if (liveEnds.isNotEmpty && f.timestampMs <= liveEnds.last + liveJitterMs) {
          if (end > liveEnds.last) liveEnds[liveEnds.length - 1] = end;
        } else {
          liveStarts.add(f.timestampMs);
          liveEnds.add(end);
        }
      } else {
        backlog++;
      }

      if (prevEnd != null) {
        final hole = f.timestampMs - prevEnd;
        if (hole > gapThresholdMs) {
          gapCount++;
          totalGap += hole;
          if (gaps.length < maxListedGaps) {
            gaps.add(TimelineGap(startMs: prevEnd, lengthMs: hole, before: prevSource!, after: f.source));
          }
        }
      }
      // Frames can overlap (bursty live arrival times); never move the end back.
      prevEnd = prevEnd == null || end > prevEnd ? end : prevEnd;
      prevSource = f.source;
    }

    var inside = 0;
    var insideSamples = 0;
    for (final f in timeline) {
      if (f.source != FrameSource.backlog) continue;
      if (_covered(liveStarts, liveEnds, f.timestampMs)) {
        inside++;
        insideSamples += opusPacketSamples(f.bytes) ?? opusSamplesPer20ms;
      }
    }

    return ContinuityStats(
      frames: timeline.length,
      liveFrames: live,
      backlogFrames: backlog,
      invalidPackets: invalid,
      audioMs: opusSamplesToMs(audioSamples),
      firstMs: timeline.isEmpty ? null : timeline.first.timestampMs,
      endMs: prevEnd,
      gaps: gaps,
      gapCount: gapCount,
      totalGapMs: totalGap,
      backlogInsideLive: inside,
      backlogInsideLiveMs: opusSamplesToMs(insideSamples),
      gapThresholdMs: gapThresholdMs,
    );
  }

  static bool _covered(List<int> starts, List<int> ends, int t) {
    var lo = 0;
    var hi = starts.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (t < starts[mid]) {
        hi = mid - 1;
      } else if (t >= ends[mid]) {
        lo = mid + 1;
      } else {
        return true;
      }
    }
    return false;
  }
}

/// Result of [SessionExporter.export]: the playable file plus everything
/// needed to judge M1 ("continuous and not fragmented").
class ExportReport {
  final String sessionId;
  final String outputPath;
  final int outputBytes;

  /// Only frames at or after this time were exported (null = whole session).
  final int? fromMs;

  /// Frames loaded from disk (within the window), before de-duplication.
  final int storedFrames;
  final ContinuityStats stats;
  final int conversations;
  final Duration conversationGap;
  final int skippedIndexLines;
  final int unindexedBytes;

  const ExportReport({
    required this.sessionId,
    required this.outputPath,
    required this.outputBytes,
    required this.fromMs,
    required this.storedFrames,
    required this.stats,
    required this.conversations,
    required this.conversationGap,
    required this.skippedIndexLines,
    required this.unindexedBytes,
  });

  int get duplicatesDropped => storedFrames - stats.frames;

  /// Nothing damaged or double-captured. Gaps alone are not damage: the
  /// pendant may simply have been off or out of range.
  bool get isIntact =>
      stats.invalidPackets == 0 && skippedIndexLines == 0 && unindexedBytes == 0 && stats.backlogInsideLive == 0;

  String summary() {
    final s = stats;
    // Backlog can be weeks old (pages recorded long before this download), so
    // show dates whenever the timeline is not a single day.
    final multiDay = s.firstMs != null && date(s.firstMs!) != date(s.endMs!);
    String at(int ms) => multiDay ? '${date(ms)} ${clock(ms)}' : clock(ms);
    final b = StringBuffer()
      ..writeln('Session $sessionId (audio received that day)'
          '${fromMs == null ? '' : ', from ${date(fromMs!)} ${clock(fromMs!)}'}')
      ..writeln(s.firstMs == null
          ? 'No audio.'
          : 'Audio ${duration(s.audioMs)} over ${duration(s.spanMs)} '
              '(${date(s.firstMs!)} ${clock(s.firstMs!)} → ${at(s.endMs!)})')
      ..writeln('Frames ${s.frames} (live ${s.liveFrames}, backlog ${s.backlogFrames}); '
          '$duplicatesDropped duplicates dropped')
      ..writeln('Gaps > ${duration(s.gapThresholdMs)}: ${s.gapCount}'
          '${s.gapCount == 0 ? '' : ', total ${duration(s.totalGapMs)} (skipped in the .ogg)'}');
    for (final g in s.gaps) {
      b.writeln('  ${at(g.startMs)}  ${duration(g.lengthMs)}  (${g.before.name} → ${g.after.name})');
    }
    if (s.gapCount > s.gaps.length) b.writeln('  … ${s.gapCount - s.gaps.length} more');
    b
      ..writeln('Unaccounted inside continuous audio: ${signedDuration(s.unaccountedMs)}'
          ' (≈0 is good; negative = dropped frames)')
      ..writeln('Backlog duplicating live audio: ${s.backlogInsideLive} frames'
          '${s.backlogInsideLive == 0 ? '' : ' (${duration(s.backlogInsideLiveMs)})'}')
      ..writeln('Invalid Opus packets: ${s.invalidPackets}; bad index lines: $skippedIndexLines; '
          'unindexed bytes: $unindexedBytes')
      ..writeln('Conversations (${conversationGap.inSeconds} s silence rule): $conversations')
      ..writeln('File: ${p.basename(outputPath)} (${(outputBytes / 1024).toStringAsFixed(1)} KB)')
      ..write(isIntact ? 'RESULT: intact' : 'RESULT: CHECK THE LINES ABOVE');
    return b.toString();
  }

  static String clock(int epochMs) {
    final t = DateTime.fromMillisecondsSinceEpoch(epochMs);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  /// Local calendar date, `yyyy-MM-dd`.
  static String date(int epochMs) {
    final t = DateTime.fromMillisecondsSinceEpoch(epochMs);
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
  }

  static String duration(int ms) {
    if (ms < 60000) return '${(ms / 1000).toStringAsFixed(1)} s';
    if (ms >= 2 * 86400000) {
      return '${ms ~/ 86400000}d ${(ms ~/ 3600000) % 24}h ${((ms ~/ 60000) % 60).toString().padLeft(2, '0')}m';
    }
    final h = ms ~/ 3600000;
    final m = (ms ~/ 60000) % 60;
    final sec = (ms ~/ 1000) % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '${h}h ${two(m)}m ${two(sec)}s' : '${m}m ${two(sec)}s';
  }

  static String signedDuration(int ms) => ms < 0 ? '-${duration(-ms)}' : '+${duration(ms)}';
}

/// M1 playback test: stored session → merged timeline → standard Ogg Opus
/// file (packets copied byte-for-byte; nothing decoded) + [ExportReport].
///
/// Gaps (pendant off / out of range, no backlog) are skipped in the file —
/// they are listed in the report instead of being filled with hours of
/// silence. Heavy for long sessions: run it off the UI isolate
/// (`Isolate.run`).
class SessionExporter {
  static Future<ExportReport> export(
    RecordingSession session, {
    required String outputPath,
    Duration? last,
    int gapThresholdMs = 1000,
    Duration conversationGap = const Duration(seconds: 30),
  }) async {
    int? fromMs;
    if (last != null) {
      final lastTs = await RecordingStore.lastTimestamp(session);
      if (lastTs != null) fromMs = lastTs - last.inMilliseconds;
    }
    final contents = await RecordingStore.readSession(session, fromMs: fromMs);
    final timeline = FrameStitcher.stitch(contents.frames);
    final stats = ContinuityStats.of(timeline, gapThresholdMs: gapThresholdMs);
    final conversations = ConversationSegmenter(silenceGap: conversationGap).segment(timeline).length;

    // Write to a temp file and rename, so a failed export never leaves a
    // truncated .ogg that looks valid.
    final out = File(outputPath);
    await out.parent.create(recursive: true);
    final tmp = File('$outputPath.part');
    final raf = tmp.openSync(mode: FileMode.write);
    try {
      final writer = OggOpusWriter(
        onPage: raf.writeFromSync,
        tags: {
          'TITLE': 'Pendant ${session.id}',
          'PENDALT_SESSION': session.id,
          if (stats.firstMs != null) 'PENDALT_START_MS': '${stats.firstMs}',
        },
      );
      var loggedInvalid = 0;
      for (final f in timeline) {
        final samples = opusPacketSamples(f.bytes);
        if (samples == null) {
          if (loggedInvalid++ < 5) {
            Logger.warning('SessionExporter: not an Opus packet, left out of the .ogg: $f '
                'first bytes ${f.bytes.take(8).toList()}');
          }
          continue;
        }
        writer.addPacket(f.bytes, samples);
      }
      writer.close();
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
    await tmp.rename(outputPath);

    final report = ExportReport(
      sessionId: session.id,
      outputPath: outputPath,
      outputBytes: await out.length(),
      fromMs: fromMs,
      storedFrames: contents.frames.length,
      stats: stats,
      conversations: conversations,
      conversationGap: conversationGap,
      skippedIndexLines: contents.skippedIndexLines,
      unindexedBytes: contents.unindexedBytes,
    );
    // The caller logs report.summary(): this may run in a background isolate,
    // whose log lines reach logcat but not the in-app log file.
    Logger.info('SessionExporter: wrote $outputPath (${stats.frames} frames, ${report.outputBytes} bytes)');
    return report;
  }
}
