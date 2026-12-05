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
    nextToSend = oldest;
    events.add('batch');
    return true;
  }

  @override
  Future<void> stopDownload() async {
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
    for (var k = 0; k < pagesPerTick && nextToSend <= newest; k++, nextToSend++) {
      if (dropOnce.remove(nextToSend)) continue;
      offloader.onPage(nextToSend + sentIndexOffset);
    }
    newest += recordsPerTick;
  }
}

class Harness {
  int nowMs = 0;
  int writeFailures = 0;
  final FakePendant pendant;
  late final BacklogOffloader offloader;

  /// Runs before each tick's pages (to inject failures, link loss...).
  void Function(int tick)? onTick;
  int ticks = 0;

  Harness(this.pendant, {bool freePages = true, int maxRounds = 10}) {
    offloader = BacklogOffloader(
      pendant: pendant,
      flushAndCountWriteFailures: () async => writeFailures,
      freePages: freePages,
      maxRounds: maxRounds,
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

  test('pagesWaiting follows the storage status arithmetic', () {
    expect(BacklogOffloader.pagesWaiting({'oldest_flash_page': 5, 'newest_flash_page': 9}), 5);
    expect(BacklogOffloader.pagesWaiting({'oldest_flash_page': 10, 'newest_flash_page': 9}), 0);
    expect(BacklogOffloader.pagesWaiting({'free_capture_pages': 1}), isNull);
    expect(BacklogOffloader.pagesWaiting(null), isNull);
  });
}
