import 'dart:async';
import 'dart:math' as math;

import '../ble/ble_logging.dart';

/// What [BacklogOffloader] needs from the pendant. Implemented over Omi's
/// `LimitlessDeviceConnection` in `RecordingController`; faked in tests.
abstract class BacklogPendant {
  /// Flash storage status (`oldest_flash_page`, `newest_flash_page`,
  /// `free_capture_pages`, `total_capture_pages`, ...), or null if the pendant
  /// did not answer.
  Future<Map<String, int>?> storageStatus();

  /// Switch the pendant to downloading stored pages (batch mode). Returns
  /// whether the switch was made.
  Future<bool> startDownload();

  /// Switch back to live streaming.
  Future<void> stopDownload();

  /// Let the connection drop pages it keeps in memory. They were already
  /// delivered (see [BacklogOffloader.onPage]) and stored.
  void releaseDownloadedPages();

  /// Tell the pendant that pages up to [upToIndex] are processed. The pendant
  /// may then free them, so this is only ever called for saved pages.
  Future<void> acknowledge(int upToIndex);
}

/// Why a download round ended.
enum RoundEnd {
  /// Every page that was stored when the round started has arrived.
  reachedNewest,

  /// Pages stopped coming.
  idle,

  /// No page came at all.
  nothingSent,

  /// [BacklogOffloader.maxRound] passed: back to live for a while.
  timeLimit,

  /// Stopped from the app ("Live mode", disconnect).
  cancelled,

  /// The Bluetooth link dropped.
  linkLost,

  /// The pendant could not be switched to batch mode.
  failedToStart,
}

/// What one download round did (logged).
class OffloadRound {
  final int number;
  final RoundEnd end;
  final int? oldestAtStart;
  final int? newestAtStart;
  final int pages;
  final int? firstIndex;
  final int? lastIndex;
  final int? ackedTo;

  /// Why pages were not freed (or stopped being freed), if they weren't.
  final String? notFreedBecause;
  final int durationMs;

  const OffloadRound({
    required this.number,
    required this.end,
    required this.oldestAtStart,
    required this.newestAtStart,
    required this.pages,
    required this.firstIndex,
    required this.lastIndex,
    required this.ackedTo,
    required this.notFreedBecause,
    required this.durationMs,
  });

  @override
  String toString() => 'round $number: ${end.name} after ${(durationMs / 1000).toStringAsFixed(1)} s, '
      '$pages pages (${firstIndex ?? '-'}..${lastIndex ?? '-'}), pendant had $oldestAtStart..$newestAtStart, '
      '${ackedTo == null ? 'nothing freed' : 'freed up to $ackedTo'}'
      '${notFreedBecause == null ? '' : ' (stopped freeing: $notFreedBecause)'}';
}

/// M1: pulls the pendant's stored audio (backlog) after a (re)connect, then
/// returns to live streaming, so a reconnect needs no button.
///
/// The pendant pauses live streaming while it sends stored pages, so this runs
/// in bounded rounds. A round ends when the pages that were stored at its start
/// have all arrived, when pages stop coming, or after [maxRound].
///
/// **Freeing pages (ACK).** Omi's connection hands back the highest page index
/// it has delivered "so ACK can advance"; the pendant then frees those pages.
/// Without an ACK every download starts again at the oldest page. Pages are
/// freed only when [freePages] is on, and only up to the last page that is
/// provably on the phone:
///  * every page from the pendant's `oldest_flash_page` up to it arrived (a
///    page lost in transit or that failed to parse leaves a hole, and the ACK
///    stops before it, so the pendant keeps it and sends it again);
///  * the frames were fsynced and no frame write failed since the round began
///    ([flushAndCountWriteFailures]).
/// Anything unexpected (no storage status, numbering that doesn't match the
/// status, pages without an index) stops freeing for the round and is logged.
class BacklogOffloader {
  final BacklogPendant pendant;

  /// Flushes the recording to storage and returns how many frame writes have
  /// failed so far (a running total).
  final Future<int> Function() flushAndCountWriteFailures;

  /// Free pages on the pendant once they are saved (see the class comment).
  /// Read on every tick, so switching it off stops freeing at once.
  bool freePages;

  final Duration tick;
  final Duration startTimeout;
  final Duration idleTimeout;
  final Duration maxRound;
  final int maxRounds;

  /// Live time between rounds, before the storage status is checked again.
  final Duration settle;

  /// Progress text while running, null when done.
  final void Function(String? progress)? onProgress;

  final Future<void> Function(Duration) _sleep;
  final int Function() _now;

  BacklogOffloader({
    required this.pendant,
    required this.flushAndCountWriteFailures,
    this.freePages = false,
    this.tick = const Duration(seconds: 2),
    this.startTimeout = const Duration(seconds: 20),
    this.idleTimeout = const Duration(seconds: 15),
    this.maxRound = const Duration(minutes: 3),
    this.maxRounds = 10,
    this.settle = const Duration(seconds: 5),
    this.onProgress,
    Future<void> Function(Duration)? sleep,
    int Function()? nowMs,
  })  : _sleep = sleep ?? ((d) => Future<void>.delayed(d)),
        _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  bool _running = false;
  bool _downloading = false;
  bool _cancel = false;
  bool _linkLost = false;
  bool _disposed = false;
  String? _pendingReason;
  bool _pendingManual = false;

  // The current round.
  final Set<int> _received = {};
  int _pagesWithoutIndex = 0;
  int? _lastPageAtMs;

  bool get isRunning => _running;

  /// True if the last round was cut by a link loss while the pendant was in
  /// batch mode (it may still be in it after reconnecting).
  bool get interruptedByLinkLoss => _interrupted;
  bool _interrupted = false;

  /// Pages the pendant holds, from its storage status (Omi's
  /// `getFlashPageCount` arithmetic), or null without a status.
  static int? pagesWaiting(Map<String, int>? status) {
    final oldest = status?['oldest_flash_page'];
    final newest = status?['newest_flash_page'];
    if (oldest == null || newest == null) return null;
    return newest >= oldest ? newest - oldest + 1 : 0;
  }

  static String describeStatus(Map<String, int>? s) {
    if (s == null) return 'no answer';
    final total = s['total_capture_pages'];
    final free = s['free_capture_pages'];
    return 'pages ${s['oldest_flash_page']}..${s['newest_flash_page']} (${pagesWaiting(s)} waiting), '
        'free $free of $total${total != null && free != null ? ' (${total - free} used)' : ''}, '
        'storage session ${s['current_storage_session']}';
  }

  /// A flash page was delivered (and handed to the store). Called for every
  /// page, including diagnostic pages without audio.
  void onPage(int? index) {
    if (!_downloading) {
      Logger.warning('BacklogOffloader: page $index arrived outside a download round (stored, not tracked)');
      return;
    }
    _lastPageAtMs = _now();
    if (index == null) {
      _pagesWithoutIndex++;
    } else {
      _received.add(index);
    }
  }

  /// Pull the backlog. [manual] (the "Pull backlog" button) downloads even if
  /// the storage status says nothing is waiting or doesn't answer. Returns the
  /// rounds run. If an offload is already running, this one runs right after it.
  Future<List<OffloadRound>> offload({required String reason, bool manual = false}) async {
    if (_disposed) return const [];
    if (_running) {
      Logger.info('BacklogOffloader: busy; "$reason" runs when the current offload ends');
      _pendingReason = reason;
      _pendingManual = _pendingManual || manual;
      return const [];
    }
    _running = true;
    _cancel = false;
    _linkLost = false;
    final rounds = <OffloadRound>[];
    try {
      onProgress?.call('checking pendant storage');
      var status = await pendant.storageStatus();
      Logger.info('BacklogOffloader: $reason; pendant storage: ${describeStatus(status)}');
      for (var n = 1; n <= maxRounds && !_cancel && !_linkLost; n++) {
        final waiting = pagesWaiting(status);
        if (!(manual && n == 1)) {
          if (waiting == null) {
            Logger.warning('BacklogOffloader: no storage status from the pendant; not downloading');
            break;
          }
          if (waiting == 0) break;
        }
        final round = await _round(n, status);
        rounds.add(round);
        Logger.info('BacklogOffloader: $round');

        if (!freePages) {
          Logger.info('BacklogOffloader: auto-offload is off, so no pages were freed; '
              'the next download starts again at the oldest page');
          break;
        }
        if (round.ackedTo == null || round.end == RoundEnd.cancelled || round.end == RoundEnd.linkLost) break;

        onProgress?.call('live for ${settle.inSeconds} s, then checking for more');
        await _sleep(settle);
        if (_cancel || _linkLost) break;
        final after = await pendant.storageStatus();
        Logger.info('BacklogOffloader: after round $n: ${describeStatus(after)}');
        final oldestBefore = status?['oldest_flash_page'];
        final oldestAfter = after?['oldest_flash_page'];
        if (oldestBefore == null || oldestAfter == null || oldestAfter <= oldestBefore) {
          Logger.warning('BacklogOffloader: freeing up to ${round.ackedTo} did not move the oldest page '
              '($oldestBefore → $oldestAfter). The pendant may not free pages on this ACK '
              '(docs/ble-protocol.md, open question 1); stopping.');
          break;
        }
        final newestBefore = round.newestAtStart;
        final newestAfter = after?['newest_flash_page'];
        if (newestBefore != null && newestAfter != null) {
          Logger.info('BacklogOffloader: the pendant stored ${newestAfter - newestBefore} new pages '
              'during round $n');
        }
        final waitingAfter = pagesWaiting(after) ?? 0;
        if (waitingAfter > 0 && waiting != null && waitingAfter >= waiting) {
          Logger.info('BacklogOffloader: $waitingAfter pages still waiting and not shrinking; '
              'they come with the next offload');
          break;
        }
        status = after;
        if (n == maxRounds && waitingAfter > 0) {
          Logger.info('BacklogOffloader: $maxRounds rounds done, $waitingAfter pages left for the next offload');
        }
      }
    } catch (e, st) {
      Logger.error('BacklogOffloader: offload ($reason) failed: $e\n$st');
    } finally {
      _running = false;
      onProgress?.call(null);
    }
    final pending = _pendingReason;
    if (pending != null && !_disposed) {
      final pendingManual = _pendingManual;
      _pendingReason = null;
      _pendingManual = false;
      unawaited(offload(reason: pending, manual: pendingManual));
    }
    return rounds;
  }

  Future<OffloadRound> _round(int n, Map<String, int>? status) async {
    final oldest = status?['oldest_flash_page'];
    final newest = status?['newest_flash_page'];
    _received.clear();
    _pagesWithoutIndex = 0;
    _lastPageAtMs = null;
    _interrupted = false;
    final startMs = _now();

    String? notFreed;
    int failuresAtStart = 0;
    if (oldest == null) notFreed = 'no storage status, so the first page to free is unknown';
    try {
      failuresAtStart = await flushAndCountWriteFailures();
    } catch (e) {
      notFreed ??= 'flushing the recording failed: $e';
    }

    onProgress?.call('round $n: starting download');
    if (!await pendant.startDownload()) {
      Logger.error('BacklogOffloader: the pendant did not switch to batch mode');
      return OffloadRound(
          number: n,
          end: RoundEnd.failedToStart,
          oldestAtStart: oldest,
          newestAtStart: newest,
          pages: 0,
          firstIndex: null,
          lastIndex: null,
          ackedTo: null,
          notFreedBecause: notFreed,
          durationMs: _now() - startMs);
    }
    _downloading = true;

    int? acked;
    int? ackable; // highest page with every page from `oldest` up to it received
    RoundEnd? end;
    var numberingChecked = false;
    var numberingFits = false;
    while (end == null) {
      await _sleep(tick);
      pendant.releaseDownloadedPages();

      if (!numberingChecked && _received.isNotEmpty && oldest != null) {
        numberingChecked = true;
        final first = _received.reduce(math.min);
        numberingFits = first == oldest;
        if (!numberingFits) {
          notFreed ??= 'the download started at page $first but the pendant reports $oldest as oldest';
          Logger.warning('BacklogOffloader: $notFreed (page numbering differs?); not freeing pages');
        }
      }

      // Free what is provably saved.
      if (!freePages) notFreed ??= 'auto-offload is off';
      if (_pagesWithoutIndex > 0) notFreed ??= '$_pagesWithoutIndex pages came without an index';
      if (oldest != null && _received.contains(oldest)) {
        var h = ackable ?? oldest;
        while (_received.contains(h + 1)) {
          h++;
        }
        ackable = h;
      }
      if (notFreed == null && !_linkLost && ackable != null && (acked == null || ackable > acked)) {
        final problem = await _unsavedFramesSince(failuresAtStart);
        if (problem != null) {
          notFreed = problem;
          Logger.error('BacklogOffloader: $problem; not freeing pages after ${acked ?? 'none'} '
              '(the pendant keeps them and sends them again)');
        } else {
          await pendant.acknowledge(ackable);
          acked = ackable;
        }
      }

      final pages = _received.length;
      onProgress?.call('round $n: $pages pages'
          '${newest != null && oldest != null ? ' of ${newest - oldest + 1}' : ''}'
          '${acked != null ? ', freed to $acked' : ''}');

      final now = _now();
      final maxIndex = _received.isEmpty ? null : _received.reduce(math.max);
      if (_linkLost) {
        end = RoundEnd.linkLost;
      } else if (_cancel) {
        end = RoundEnd.cancelled;
      } else if (numberingFits && newest != null && maxIndex != null && maxIndex >= newest) {
        end = RoundEnd.reachedNewest;
      } else if (_lastPageAtMs == null && now - startMs >= startTimeout.inMilliseconds) {
        end = RoundEnd.nothingSent;
      } else if (_lastPageAtMs != null && now - _lastPageAtMs! >= idleTimeout.inMilliseconds) {
        end = RoundEnd.idle;
      } else if (now - startMs >= maxRound.inMilliseconds) {
        end = RoundEnd.timeLimit;
      }
    }

    final maxIndex = _received.isEmpty ? null : _received.reduce(math.max);
    if (ackable != null && maxIndex != null && ackable < maxIndex && notFreed == null) {
      final missing = [
        for (var i = ackable + 1; i < maxIndex && i <= ackable + 5; i++)
          if (!_received.contains(i)) i
      ];
      Logger.warning('BacklogOffloader: pages missing after $ackable (first: $missing): '
          'not freed past them, the pendant sends them again');
    }
    _interrupted = end == RoundEnd.linkLost;
    final round = OffloadRound(
        number: n,
        end: end,
        oldestAtStart: oldest,
        newestAtStart: newest,
        pages: _received.length,
        firstIndex: _received.isEmpty ? null : _received.reduce(math.min),
        lastIndex: maxIndex,
        ackedTo: acked,
        notFreedBecause: notFreed,
        durationMs: _now() - startMs);
    onProgress?.call('round $n: back to live');
    // Pages still arriving until the pendant switches are stored as usual;
    // they are not freed, so the pendant sends them again next time.
    await pendant.stopDownload();
    _downloading = false;
    return round;
  }

  /// Null if every frame handed to the store so far is fsynced and none failed
  /// since [failuresAtStart]; otherwise why not.
  Future<String?> _unsavedFramesSince(int failuresAtStart) async {
    try {
      final failures = await flushAndCountWriteFailures();
      if (failures != failuresAtStart) return '${failures - failuresAtStart} frame writes failed during the download';
      return null;
    } catch (e) {
      return 'flushing the recording failed: $e';
    }
  }

  /// Stop the running offload at the next tick ("Live mode").
  void cancel() {
    if (_running) _cancel = true;
  }

  /// The Bluetooth link dropped: end the round without freeing anything more.
  void linkLost() {
    if (_running) {
      _linkLost = true;
      Logger.warning('BacklogOffloader: link lost during the offload');
    }
  }

  /// Stop for good (disconnect): ends the running round without freeing
  /// anything more, and drops any pending offload.
  void dispose() {
    _disposed = true;
    _pendingReason = null;
    if (_running) {
      _cancel = true;
      _linkLost = true;
    }
  }
}
