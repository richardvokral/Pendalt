import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/backlog_offloader.dart';

/// A scripted pendant: stores pages [oldest]..[newest]; a download sends them
/// from [oldest] up, [pagesPerTick] per tick; an ACK frees pages up to it.
class FakePendant implements BacklogPendant {
  int oldest;
  int newest;
  int pagesPerTick;

  /// Pages lost in transit the first time they are sent.
  final Set<int> dropOnce;

  /// Pages the pendant stores per tick while downloading (it keeps recording).
  int recordsPerTick = 0;

  /// The pendant numbers the pages it sends differently from its status.
  int sentIndexOffset = 0;
  bool freesOnAck = true;
  bool statusAnswers = true;

  /// A download continues where the last one in this connection stopped
  /// instead of at the oldest page (seen on the real pendant).
  bool resumes = false;

  /// Pages still sent while the pendant switches back to live.
  int inFlightOnStop = 0;

  late BacklogOffloader offloader;
  bool batch = false;
  int nextToSend = 0;
  int downloads = 0;
  int releases = 0;
  final List<int> acks = [];
  final List<String> events = [];

  FakePendant({required this.oldest, required this.newest, this.pagesPerTick = 10, Set<int>? dropOnce})
      : dropOnce = dropOnce ?? {};

  @override
  Future<Map<String, int>?> storageStatus() async => statusAnswers
      ? {
          'oldest_flash_page': oldest,
          'newest_flash_page': newest,
          'free_capture_pages': 10000 - (newest - oldest + 1),
          'total_capture_pages': 10000,
          'current_storage_session': 3,
        }
      : null;

  @override
  Future<bool> startDownload() async {
    batch = true;
    downloads++;
    if (!resumes || nextToSend < oldest) nextToSend = oldest;
    events.add('batch');
    return true;
  }

  @override
  Future<void> stopDownload() async {
    if (batch) _send(inFlightOnStop);
    batch = false;
    events.add('live');
  }

  @override
  void releaseDownloadedPages() => releases++;

  @override
  Future<void> acknowledge(int upToIndex) async {
    acks.add(upToIndex);
    events.add('ack $upToIndex');
    if (freesOnAck) oldest = upToIndex + 1;
  }

  /// One tick of pendant time.
  void tick() {
    if (!batch) return;
    _send(pagesPerTick);
    newest += recordsPerTick;
  }

  void _send(int pages) {
    for (var k = 0; k < pages && nextToSend <= newest; k++, nextToSend++) {
      if (dropOnce.remove(nextToSend)) continue;
      offloader.onPage(nextToSend + sentIndexOffset, timestampMs: pageTimeMs(nextToSend));
    }
  }
}

/// When the fake pendant recorded page [index].
int pageTimeMs(int index) => 1700000000000 + index * 1500;

class Harness {
  int nowMs = 0;
  int writeFailures = 0;
  final FakePendant pendant;
  late final BacklogOffloader offloader;

  /// Runs before each tick's pages (to inject failures, link loss...).
  void Function(int tick)? onTick;
  int ticks = 0;

  Harness(this.pendant,
      {bool freePages = true,
      int maxRounds = 10,
      Duration maxRound = const Duration(minutes: 3),
      void Function(ResumeGap?)? onResumeGap}) {
    offloader = BacklogOffloader(
      pendant: pendant,
      onResumeGap: onResumeGap,
      flushAndCountWriteFailures: () async => writeFailures,
      freePages: freePages,
      maxRounds: maxRounds,
      maxRound: maxRound,
      sleep: (d) async {
        nowMs += d.inMilliseconds;
        if (d == offloader.tick) {
          ticks++;
          onTick?.call(ticks);
          pendant.tick();
        }
      },
      nowMs: () => nowMs,
    );
    pendant.offloader = offloader;
  }
}

void main() {
  test('downloads every stored page, frees exactly those, returns to live', () async {
    final h = Harness(FakePendant(oldest: 100, newest: 159));
    final rounds = await h.offloader.offload(reason: 'reconnect');

    expect(rounds.length, 1);
    expect(rounds.single.end, RoundEnd.reachedNewest);
    expect(rounds.single.pages, 60);
    expect(rounds.single.ackedTo, 159);
    expect(h.pendant.acks, [109, 119, 129, 139, 149, 159], reason: 'freed as pages are saved, in order');
    expect(h.pendant.oldest, 160);
    expect(h.pendant.batch, isFalse);
    expect(h.pendant.releases, greaterThan(0));
    expect(h.offloader.isRunning, isFalse);
  });

  test('pages the pendant records during a download come in follow-up rounds', () async {
    final p = FakePendant(oldest: 100, newest: 159)..recordsPerTick = 1;
    final h = Harness(p);
    final rounds = await h.offloader.offload(reason: 'reconnect');

    expect(rounds.length, greaterThan(1));
    expect(rounds.first.end, RoundEnd.reachedNewest);
    // Each round gets what was stored before it started; the remainder
    // shrinks until it no longer does (≤ 1 page left for the next offload).
    expect(p.newest - p.oldest + 1, lessThanOrEqualTo(1));
    expect(p.acks, orderedEquals([...p.acks]..sort()));
    expect(p.events.last, 'live');
  });

  test('a page lost in transit is not freed; the pendant sends it again', () async {
    final p = FakePendant(oldest: 100, newest: 159, dropOnce: {130});
    final h = Harness(p);
    final rounds = await h.offloader.offload(reason: 'reconnect');

    expect(rounds.first.ackedTo, 129, reason: 'freeing stops before the hole');
    expect(rounds.first.end, RoundEnd.reachedNewest);
    expect(rounds[1].firstIndex, 130, reason: 'the next round starts at the missing page');
    expect(p.acks.last, 159);
    expect(p.oldest, 160);
  });

  test('a failed frame write stops freeing; the unsaved pages are downloaded again', () async {
    final p = FakePendant(oldest: 100, newest: 159);
    final h = Harness(p);
    h.onTick = (t) {
      if (t == 3) h.writeFailures++; // a write of a page from tick 3 fails
    };
    final rounds = await h.offloader.offload(reason: 'reconnect');

    expect(rounds.first.ackedTo, 119, reason: 'pages up to the last clean flush');
    expect(rounds.first.notFreedBecause, contains('frame writes failed'));
    expect(rounds[1].firstIndex, 120);
    expect(rounds[1].ackedTo, 159, reason: 're-downloaded and saved this time');
  });

  test('with auto-offload off: one round, nothing freed, back to live', () async {
    final p = FakePendant(oldest: 100, newest: 159);
    final h = Harness(p, freePages: false);
    final rounds = await h.offloader.offload(reason: 'Pull backlog', manual: true);

    expect(rounds.length, 1);
    expect(rounds.single.pages, 60);
    expect(rounds.single.ackedTo, isNull);
    expect(rounds.single.notFreedBecause, 'auto-offload is off');
    expect(p.acks, isEmpty);
    expect((p.oldest, p.batch), (100, false));
  });

  test('switching auto-offload off mid-download stops freeing at once', () async {
    final p = FakePendant(oldest: 100, newest: 159);
    final h = Harness(p);
    h.onTick = (t) {
      if (t == 3) h.offloader.freePages = false;
    };
    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(p.acks, [109, 119]);
    expect(rounds.length, 1);
  });

  test('nothing waiting: the pendant is not switched to batch mode', () async {
    final p = FakePendant(oldest: 160, newest: 159);
    final h = Harness(p);
    expect(await h.offloader.offload(reason: 'connect'), isEmpty);
    expect(p.downloads, 0);
  });

  test('no storage status: automatic offload skips, manual pull downloads without freeing', () async {
    final p = FakePendant(oldest: 100, newest: 119)..statusAnswers = false;
    final h = Harness(p);
    expect(await h.offloader.offload(reason: 'reconnect'), isEmpty);
    expect(p.downloads, 0);

    final rounds = await h.offloader.offload(reason: 'Pull backlog', manual: true);
    expect(rounds.single.pages, 20);
    expect(rounds.single.ackedTo, isNull);
    expect(rounds.single.notFreedBecause, contains('no storage status'));
    expect(rounds.single.end, RoundEnd.idle);
  });

  test('an ACK that frees nothing stops after one round (open question 1)', () async {
    final p = FakePendant(oldest: 100, newest: 159)..freesOnAck = false;
    final h = Harness(p);
    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(rounds.length, 1);
    expect(p.downloads, 1);
  });

  test('page numbers that do not match the storage status: nothing is freed', () async {
    final p = FakePendant(oldest: 100, newest: 159)..sentIndexOffset = 5000;
    final h = Harness(p);
    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(rounds.single.ackedTo, isNull);
    expect(rounds.single.notFreedBecause, contains('started at page 5100'));
    expect(rounds.single.end, RoundEnd.idle, reason: 'no "reached newest" shortcut with foreign numbers');
    expect(p.acks, isEmpty);
  });

  test('a pendant that sends nothing: the round ends after the start timeout', () async {
    final p = FakePendant(oldest: 100, newest: 159, pagesPerTick: 0);
    final h = Harness(p);
    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(rounds.single.end, RoundEnd.nothingSent);
    expect(rounds.single.durationMs, h.offloader.startTimeout.inMilliseconds);
    expect(p.batch, isFalse);
  });

  test('a long backlog is pulled in time-limited rounds with live in between', () async {
    final p = FakePendant(oldest: 0, newest: 999, pagesPerTick: 2);
    final h = Harness(p, maxRounds: 3);
    final rounds = await h.offloader.offload(reason: 'connect');
    expect(rounds.map((r) => r.end), everyElement(RoundEnd.timeLimit));
    expect(rounds.length, 3);
    // 3 min at 2 pages per 2 s tick = 180 pages per round.
    expect(p.oldest, 540);
    expect(p.events.where((e) => e == 'live').length, 3);
  });

  test('link loss ends the round without freeing more; the pendant may still be in batch mode', () async {
    final p = FakePendant(oldest: 100, newest: 159);
    final h = Harness(p);
    h.onTick = (t) {
      if (t == 3) h.offloader.linkLost();
    };
    final rounds = await h.offloader.offload(reason: 'connect');
    expect(rounds.single.end, RoundEnd.linkLost);
    expect(p.acks, [109, 119]);
    expect(h.offloader.interruptedByLinkLoss, isTrue);
  });

  test('"Live mode" cancels; a trigger during an offload runs after it', () async {
    final p = FakePendant(oldest: 100, newest: 159, pagesPerTick: 5);
    final h = Harness(p);
    late Future<List<OffloadRound>> second;
    h.onTick = (t) {
      if (t == 2) second = h.offloader.offload(reason: 'reconnect');
      if (t == 3) h.offloader.cancel();
    };
    final first = await h.offloader.offload(reason: 'connect');
    expect(first.single.end, RoundEnd.cancelled);
    expect(await second, isEmpty, reason: 'queued, not run in parallel');
    // The queued offload starts once the first one ends.
    while (h.offloader.isRunning || p.oldest < 160) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(p.acks.last, 159);
    expect(p.downloads, 2);
  });

  // Device log, 2026-12-05: a round began at page 20596 while the pendant's
  // oldest page was 20536, and the strict "first page == oldest" rule froze
  // freeing. The pages in between had arrived after the previous round's last
  // ACK, while the pendant switched back to live.
  test('the pendant resumes where it stopped: pages that came while switching to live are freed next round',
      () async {
    final p = FakePendant(oldest: 100, newest: 159)
      ..resumes = true
      ..inFlightOnStop = 5;
    final h = Harness(p, maxRound: const Duration(seconds: 6));
    final rounds = await h.offloader.offload(reason: 'reconnect');

    expect(rounds.first.end, RoundEnd.timeLimit);
    expect(rounds.first.ackedTo, 129);
    expect(rounds[1].firstIndex, 135, reason: 'resumed after the 5 pages in flight');
    expect(rounds[1].notFreedBecause, isNull);
    expect(p.acks, [109, 119, 129, 144, 154, 159], reason: '130..134 freed with the first ACK of round 2');
    expect(p.oldest, 160);
  });

  test('a page that arrives after the round is over is checked and freed in the next offload', () async {
    final p = FakePendant(oldest: 100, newest: 159)..resumes = true;
    final h = Harness(p, maxRounds: 1, maxRound: const Duration(seconds: 6));
    await h.offloader.offload(reason: 'connect');
    expect((p.acks.last, p.nextToSend), (129, 130));

    // Late notifications, after the switch to live.
    for (var i = 130; i < 135; i++) {
      h.offloader.onPage(i);
    }
    p.nextToSend = 135;

    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(rounds.single.firstIndex, 135);
    expect(p.acks, [109, 119, 129, 144, 154, 159]);
  });

  test('late pages are not counted as saved if a frame write failed after them', () async {
    final p = FakePendant(oldest: 100, newest: 159)..resumes = true;
    final h = Harness(p, maxRounds: 1, maxRound: const Duration(seconds: 6));
    await h.offloader.offload(reason: 'connect');
    for (var i = 130; i < 135; i++) {
      h.offloader.onPage(i);
    }
    h.writeFailures++;
    p.nextToSend = 135;

    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(p.acks, [109, 119, 129]);
    expect(rounds.single.notFreedBecause, contains('page 130 is not on the phone'));
  });

  test('a download that resumes past pages the phone never got frees nothing', () async {
    final p = FakePendant(oldest: 100, newest: 159)..resumes = true;
    p.nextToSend = 130; // an earlier download got this far; its pages were lost
    final h = Harness(p);
    final rounds = await h.offloader.offload(reason: 'reconnect');

    expect(rounds.single.firstIndex, 130);
    expect(rounds.single.end, RoundEnd.reachedNewest);
    expect(rounds.single.ackedTo, isNull);
    expect(rounds.single.notFreedBecause, contains('page 100 is not on the phone'));
    expect(rounds.single.notFreedBecause, contains('resumed its download at page 130'));
    expect(p.acks, isEmpty);
  });

  test('saved page numbers are forgotten when the pendant numbers its pages differently', () async {
    final p = FakePendant(oldest: 100, newest: 159);
    final h = Harness(p, freePages: false);
    await h.offloader.offload(reason: 'Pull backlog', manual: true); // 100..159 saved, nothing freed

    // The pendant now holds other pages under overlapping numbers (reset?)
    // and resumes at 120: without forgetting, 100..119 would be freed unseen.
    p
      ..newest = 129
      ..resumes = true
      ..nextToSend = 120;
    h.offloader.freePages = true;
    final rounds = await h.offloader.offload(reason: 'reconnect');
    expect(p.acks, isEmpty);
    expect(rounds.single.notFreedBecause, contains('page 100 is not on the phone'));
  });

  group('pages the pendant never sends (a resume gap)', () {
    /// Round 1 of every test: the pendant (100..159) resumes at 130, as if an
    /// earlier download got that far and its pages were lost.
    Future<(Harness, List<ResumeGap?>)> gapFound() async {
      final gaps = <ResumeGap?>[];
      final p = FakePendant(oldest: 100, newest: 159)
        ..resumes = true
        ..nextToSend = 130;
      final h = Harness(p, onResumeGap: gaps.add);
      final rounds = await h.offloader.offload(reason: 'reconnect');
      expect(rounds.single.ackedTo, isNull);
      return (h, gaps);
    }

    test('is reported with its range and the time of the page the download resumed at', () async {
      final (h, gaps) = await gapFound();
      final gap = gaps.single!;
      expect((gap.from, gap.to, gap.missing, gap.resumedAt), (100, 129, 30, 130));
      expect(gap.resumedAtMs, pageTimeMs(130));
      expect(h.offloader.resumeGap, gap);
      expect(h.pendant.acks, isEmpty);
    });

    test('once approved, a new connection frees it with the saved pages after it', () async {
      final (h, gaps) = await gapFound();
      final p = h.pendant;
      h.offloader
        ..linkLost() // a new connection: the pendant starts at 130 again
        ..approvedGap = gaps.single;
      p.nextToSend = 130;
      final rounds = await h.offloader.offload(reason: 'reconnect');

      expect(rounds.first.ackedTo, 159);
      expect(p.acks.first, 159, reason: 'the approved 100..129, then 130..159 saved in the first offload');
      expect(p.oldest, 160);
      expect(gaps.last, isNull, reason: 'the gap is gone');
      expect(h.offloader.resumeGap, isNull);
      expect(h.offloader.approvedGap, isNull, reason: 'the approval is used up');
    });

    test('once approved on the same link, it is freed even if nothing new is sent', () async {
      final (h, gaps) = await gapFound();
      final p = h.pendant; // resumes after 159: nothing left to send
      h.offloader.approvedGap = gaps.single;
      final rounds = await h.offloader.offload(reason: 'Free pages button', manual: true);

      expect(rounds.first.end, RoundEnd.nothingSent);
      expect(p.acks, [159]);
      expect(p.oldest, 160);
      expect(gaps.last, isNull);
    });

    test('after a link loss, nothing is freed before a page proves the numbering again', () async {
      final (h, gaps) = await gapFound();
      final p = h.pendant;
      h.offloader
        ..linkLost()
        ..approvedGap = gaps.single;
      final rounds = await h.offloader.offload(reason: 'reconnect', manual: true);

      expect(rounds.single.end, RoundEnd.nothingSent);
      expect(p.acks, isEmpty);
    });

    test('an approval frees only its own range', () async {
      final (h, gaps) = await gapFound();
      final p = h.pendant;
      final gap = gaps.single!;
      h.offloader.approvedGap = ResumeGap(from: 110, to: gap.to, missing: 20, resumedAt: gap.resumedAt);
      p.nextToSend = 130;
      final rounds = await h.offloader.offload(reason: 'reconnect');

      expect(p.acks, isEmpty, reason: '100..109 are neither saved nor approved');
      expect(rounds.single.notFreedBecause, contains('page 100 is not on the phone'));
    });

    test('an approval is dropped when the pendant numbers its pages differently', () async {
      final (h, gaps) = await gapFound();
      final p = h.pendant
        ..oldest = 0
        ..newest = 50
        ..nextToSend = 0;
      h.offloader.approvedGap = gaps.single;
      await h.offloader.offload(reason: 'reconnect');

      expect(h.offloader.approvedGap, isNull);
      expect(gaps.last, isNull);
      expect(p.acks.first, 9, reason: 'pages 0.. are freed as they are saved, as usual');
    });
  });

  test('pagesWaiting follows the storage status arithmetic', () {
    expect(BacklogOffloader.pagesWaiting({'oldest_flash_page': 5, 'newest_flash_page': 9}), 5);
    expect(BacklogOffloader.pagesWaiting({'oldest_flash_page': 10, 'newest_flash_page': 9}), 0);
    expect(BacklogOffloader.pagesWaiting({'free_capture_pages': 1}), isNull);
    expect(BacklogOffloader.pagesWaiting(null), isNull);
  });
}
