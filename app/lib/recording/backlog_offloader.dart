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

/// Pages the pendant holds but does not send: its download began past its
/// oldest page, at [resumedAt], and [missing] of the pages [from]..[to] are
/// not on the phone. Until they are freed, no page after them can be freed.
class ResumeGap {
  final int from;
  final int to;
  final int missing;
  final int resumedAt;

  /// When the page at [resumedAt] was recorded (the pendant's clock), if known:
  /// the missing pages are older.
  final int? resumedAtMs;

  const ResumeGap({
    required this.from,
    required this.to,
    required this.missing,
    required this.resumedAt,
    this.resumedAtMs,
  });

  bool covers(int index) => index >= from && index <= to;

  @override
  bool operator ==(Object other) =>
      other is ResumeGap && other.from == from && other.to == to && other.missing == missing;

  @override
  int get hashCode => Object.hash(from, to, missing);

  @override
  String toString() => 'pages $from..$to ($missing not on the phone; the download resumed at $resumedAt)';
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
/// Without an ACK a new connection's download starts again at the oldest page.
/// Pages are freed only when [freePages] is on, and only up to the last page
/// that is provably on the phone:
///  * a page counts as saved once a flush after its frames completed with no
///    frame write failing since the previous check ([flushAndCountWriteFailures],
///    checked every tick). A window with a failure is never counted, so its
///    pages stay on the pendant and come again;
///  * every page from the pendant's `oldest_flash_page` up to it is saved (a
///    page lost in transit or that failed to parse leaves a hole, and the ACK
///    stops before it).
/// Saved pages are remembered across rounds, because within one connection the
/// pendant resumes a download where the last one stopped (seen on the device:
/// a round began at page 20596 while the oldest page was 20536, the pages
/// that arrived after the previous round's last ACK). Anything unexpected (no
/// storage status, numbering that doesn't match the status, pages without an
/// index) stops freeing for the round and is logged.
///
/// **Pages the pendant never sends.** Seen on the device: downloads on every
/// new connection began at 20596 while the oldest page was 20536, so the
/// phone never got 20536..20595 and nothing could be freed. Such a gap is
/// reported ([resumeGap], [onResumeGap]); only if the person approves it
/// ([approvedGap], the Pendant tab's confirmation) are exactly those pages
/// freed along with the saved ones after them.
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

  /// The pendant resumed its download past pages the phone doesn't have
  /// ([ResumeGap]), or (null) such a gap is gone.
  final void Function(ResumeGap? gap)? onResumeGap;

  /// Pages the person agreed to free although the phone doesn't have them
  /// (a [resumeGap] shown to them). Only this exact range, only while the
  /// pendant still holds it; read on every tick.
  ResumeGap? approvedGap;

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
    this.onResumeGap,
    this.approvedGap,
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
  final Set<int> _roundPages = {};
  int _pagesWithoutIndex = 0;
  int? _lastPageAtMs;

  // Across rounds and offloads (one connection; the offloader is made per
  // connect). Pages delivered but not yet checked, and pages provably saved.
  final Set<int> _unchecked = {};
  final Set<int> _saved = {};

  /// A round's page numbers matched the storage status, and the link has not
  /// dropped since: pages saved earlier may be freed before this round's
  /// first page arrives.
  bool _numberingTrusted = false;

  // The lowest page of the current round and its timestamp.
  int? _roundLowest;
  int? _roundLowestAtMs;

  /// The last [ResumeGap] found, until the pendant no longer holds it.
  ResumeGap? get resumeGap => _gap;
  ResumeGap? _gap;

  /// Write failures counted by the last check, or null if unknown (no check
  /// yet, or the flush failed): pages delivered before the next check are then
  /// not counted as saved.
  int? _failuresAtLastCheck;

  /// Pages that arrived after a round had switched back to live.
  int _late = 0;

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
  ///
  /// Pages still in flight when a round switches back to live arrive after it;
  /// they are checked and freed in a later round.
  /// [timestampMs]: when the pendant recorded the page, if valid.
  void onPage(int? index, {int? timestampMs}) {
    if (_downloading) {
      _lastPageAtMs = _now();
      if (index == null) {
        _pagesWithoutIndex++;
      } else {
        _roundPages.add(index);
        _unchecked.add(index);
        if (_roundLowest == null || index < _roundLowest!) {
          _roundLowest = index;
          _roundLowestAtMs = timestampMs;
        }
      }
      return;
    }
    if (index == null) {
      Logger.warning('BacklogOffloader: a page without an index arrived outside a download (stored)');
      return;
    }
    _unchecked.add(index);
    if (_late++ == 0) {
      Logger.info('BacklogOffloader: page $index arrived after the download switched back to live '
          '(stored; freed in a later round once checked)');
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
      _forgetGapsNotOn(status?['oldest_flash_page'], status?['newest_flash_page']);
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
        _forgetGapsNotOn(after?['oldest_flash_page'], after?['newest_flash_page']);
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
    _roundPages.clear();
    _roundLowest = null;
    _roundLowestAtMs = null;
    _pagesWithoutIndex = 0;
    _lastPageAtMs = null;
    _interrupted = false;
    final startMs = _now();

    if (_late > 0) {
      Logger.info('BacklogOffloader: $_late pages arrived after the last download switched back to live');
      _late = 0;
    }
    // Check the pages that came after the last round, and set the baseline.
    final lateProblem = await _checkpoint(force: true);
    if (lateProblem != null) {
      Logger.warning('BacklogOffloader: pages delivered since the last check are not counted as saved: '
          '$lateProblem (the pendant keeps them)');
    }
    _forgetPagesNotOn(oldest, newest);
    _forgetGapsNotOn(oldest, newest);

    String? notFreed;
    if (oldest == null) notFreed = 'no storage status, so the first page to free is unknown';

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
    int? ackable; // highest page with every page from `oldest` up to it saved
    int? first;
    RoundEnd? end;
    // Pages saved in earlier rounds of this link may be freed before this
    // round's first page; the first page is checked again below.
    var numberingFits = _numberingTrusted && oldest != null;
    var approvedLogged = false;
    while (end == null) {
      await _sleep(tick);
      pendant.releaseDownloadedPages();

      final problem = await _checkpoint();
      if (problem != null && notFreed == null) {
        notFreed = problem;
        Logger.error('BacklogOffloader: $problem; not freeing pages after ${acked ?? 'none'} this round '
            '(the pendant keeps them and sends them again)');
      }

      if (first == null && _roundPages.isNotEmpty && oldest != null) {
        first = _roundPages.reduce(math.min);
        // The pendant may resume where an earlier download in this connection
        // stopped, so the first page can be past `oldest`; never before it, and
        // never past what it had stored (+1: a page recorded since the status).
        numberingFits = first >= oldest && (newest == null || first <= newest + 1);
        _numberingTrusted = numberingFits;
        if (!numberingFits) {
          notFreed ??= 'the download started at page $first but the pendant reports $oldest..$newest';
          Logger.warning('BacklogOffloader: $notFreed (page numbering differs?); not freeing pages');
        } else if (first > oldest) {
          final missing = _countMissing(oldest, first - 1);
          final approved = approvedGap;
          final covered = approved != null && approved.from <= oldest && approved.to >= first - 1;
          Logger.info('BacklogOffloader: the pendant resumed its download at page $first; '
              'pages $oldest..${first - 1} ${missing == 0 ? 'were saved earlier' : 'include $missing not on the phone'}'
              '${missing > 0 && covered ? ' (approved to free)' : ''}');
          if (missing > 0) {
            _setGap(ResumeGap(
              from: oldest,
              to: first - 1,
              missing: missing,
              resumedAt: first,
              resumedAtMs: first == _roundLowest ? _roundLowestAtMs : null,
            ));
          }
        }
      }

      // Free what is provably saved.
      if (!freePages) notFreed ??= 'auto-offload is off';
      if (_pagesWithoutIndex > 0) notFreed ??= '$_pagesWithoutIndex pages came without an index';
      if (oldest != null) {
        var h = ackable ?? oldest - 1;
        while (_freeable(h + 1)) {
          h++;
        }
        if (h >= oldest) ackable = h;
      }
      if (notFreed == null && numberingFits && !_linkLost && ackable != null && (acked == null || ackable > acked)) {
        final approved = approvedGap;
        if (!approvedLogged && approved != null && oldest != null && oldest <= approved.to) {
          final from = math.max(oldest, approved.from);
          final upTo = math.min(ackable, approved.to);
          final unsaved = upTo >= from ? _countMissing(from, upTo) : 0;
          if (unsaved > 0) {
            approvedLogged = true;
            Logger.warning('BacklogOffloader: freeing pages $from..$upTo although $unsaved of them are not on the '
                'phone: the pendant never sends them, and freeing them was approved on the Pendant tab');
          }
        }
        await pendant.acknowledge(ackable);
        acked = ackable;
      }

      final pages = _roundPages.length;
      onProgress?.call('round $n: $pages pages'
          '${newest != null && oldest != null ? ' of ${newest - oldest + 1}' : ''}'
          '${acked != null ? ', freed to $acked' : ''}');

      final now = _now();
      final maxIndex = _roundPages.isEmpty ? null : _roundPages.reduce(math.max);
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

    final maxIndex = _roundPages.isEmpty ? null : _roundPages.reduce(math.max);
    if (notFreed == null && numberingFits && oldest != null && maxIndex != null) {
      final upTo = ackable ?? oldest - 1;
      if (upTo < maxIndex) {
        final next = upTo + 1;
        final missing = [
          for (var i = next; i <= maxIndex && i <= next + 50; i++)
            if (!_freeable(i)) i
        ].take(5).toList();
        notFreed = first != null && next < first
            ? 'page $next is not on the phone: the pendant resumed its download at page $first '
                '(on a new connection it starts again at the oldest page)'
            : 'page $next is not on the phone';
        Logger.warning('BacklogOffloader: not freed past $upTo, pages missing (first: $missing); '
            'the pendant keeps them and sends them again');
      }
    }
    _interrupted = end == RoundEnd.linkLost;
    final round = OffloadRound(
        number: n,
        end: end,
        oldestAtStart: oldest,
        newestAtStart: newest,
        pages: _roundPages.length,
        firstIndex: _roundPages.isEmpty ? null : _roundPages.reduce(math.min),
        lastIndex: maxIndex,
        ackedTo: acked,
        notFreedBecause: notFreed,
        durationMs: _now() - startMs);
    onProgress?.call('round $n: back to live');
    // Pages that complete while the pendant switches still arrive as backlog
    // pages; check them now so a later round can free them.
    await pendant.stopDownload();
    _downloading = false;
    final stopProblem = await _checkpoint();
    if (stopProblem != null) {
      Logger.warning('BacklogOffloader: pages that arrived while switching back to live are not counted as '
          'saved: $stopProblem (the pendant keeps them)');
    }
    return round;
  }

  /// Counts the pages delivered since the last check as saved if a flush after
  /// them completed and no frame write failed since the last check. Null if
  /// so (or nothing to check), otherwise why not; those pages are then never
  /// counted, and the pendant sends them again. [force]: flush even with no
  /// page to check, to set the baseline.
  Future<String?> _checkpoint({bool force = false}) async {
    if (_unchecked.isEmpty && !force) return null;
    final batch = Set.of(_unchecked);
    _unchecked.removeAll(batch);
    final base = _failuresAtLastCheck;
    final int failures;
    try {
      failures = await flushAndCountWriteFailures();
    } catch (e) {
      _failuresAtLastCheck = null;
      return batch.isEmpty ? null : 'flushing the recording failed: $e';
    }
    _failuresAtLastCheck = failures;
    if (batch.isEmpty) return null;
    if (base == null) return 'no clean flush before these pages';
    if (failures != base) return '${failures - base} frame writes failed during the download';
    _saved.addAll(batch);
    return null;
  }

  /// Saved pages the pendant no longer holds are dropped. A saved page past its
  /// newest page means the pendant numbers pages differently now (reset?), so
  /// none of the saved numbers can be trusted.
  void _forgetPagesNotOn(int? oldest, int? newest) {
    if (oldest == null || newest == null || _saved.isEmpty) return;
    final highest = _saved.reduce(math.max);
    if (highest > newest) {
      Logger.warning('BacklogOffloader: page $highest was saved but the pendant now reports $oldest..$newest; '
          'its page numbers changed, so earlier saved pages are not freed without downloading them again');
      _saved.clear();
      _numberingTrusted = false;
      return;
    }
    _saved.removeWhere((i) => i < oldest);
  }

  /// Saved, or approved to free although not on the phone ([approvedGap]).
  bool _freeable(int index) => _saved.contains(index) || (approvedGap?.covers(index) ?? false);

  void _setGap(ResumeGap gap) {
    if (gap == _gap) return;
    _gap = gap;
    onResumeGap?.call(gap);
  }

  /// A gap (found or approved) the pendant no longer holds is done: its
  /// pages were freed. One past the pendant's newest page means its numbering
  /// changed, so an approval no longer says which pages.
  void _forgetGapsNotOn(int? oldest, int? newest) {
    if (oldest == null || newest == null) return;
    final approved = approvedGap;
    if (approved != null && (oldest > approved.to || approved.to > newest)) {
      Logger.info(oldest > approved.to
          ? 'BacklogOffloader: the approved pages ${approved.from}..${approved.to} are freed'
          : 'BacklogOffloader: the pendant now reports $oldest..$newest, so the approval to free '
              '${approved.from}..${approved.to} no longer applies');
      approvedGap = null;
    }
    final gap = _gap;
    if (gap != null && (oldest > gap.to || gap.to > newest)) {
      _gap = null;
      onResumeGap?.call(null);
    }
  }

  int _countMissing(int from, int to) {
    var missing = 0;
    for (var i = from; i <= to; i++) {
      if (!_saved.contains(i)) missing++;
    }
    return missing;
  }

  /// Stop the running offload at the next tick ("Live mode").
  void cancel() {
    if (_running) _cancel = true;
  }

  /// The Bluetooth link dropped: end the round without freeing anything more.
  void linkLost() {
    // A new link: page numbers are checked against the status again first.
    _numberingTrusted = false;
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
