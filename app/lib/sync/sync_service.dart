import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../api/pendalt_api.dart';
import '../ble/ble_logging.dart';
import '../build_info.dart';
import '../recording/capture_settings.dart';
import 'chunker.dart';
import 'cloud_models.dart';
import 'day_catalog.dart';
import 'log_outbox.dart';
import 'sync_ledger.dart';
import 'window_prep.dart';

class SyncStatus {
  final bool running;

  /// One line for the screen.
  final String message;
  final String? error;
  final DateTime? lastSync;

  /// Hours of audio waiting to be cut and uploaded.
  final int pendingWindows;

  /// How far this pass's uploads are, 0–1 (null: not uploading).
  final double? progress;

  const SyncStatus(
      {this.running = false, this.message = '', this.error, this.lastSync, this.pendingWindows = 0, this.progress});

  /// The message with the upload percentage, for the screen.
  String get line => progress == null ? message : '$message · ${(progress! * 100).floor()} %';

  SyncStatus copyWith(
          {bool? running,
          String? message,
          String? error,
          bool clearError = false,
          DateTime? lastSync,
          int? pendingWindows,
          double? progress,
          bool clearProgress = false}) =>
      SyncStatus(
        running: running ?? this.running,
        message: message ?? this.message,
        error: clearError ? null : (error ?? this.error),
        lastSync: lastSync ?? this.lastSync,
        pendingWindows: pendingWindows ?? this.pendingWindows,
        progress: clearProgress ? null : (progress ?? this.progress),
      );
}

/// A day as the Days screen lists it: what the phone holds and what the
/// server made of it.
class DayRow {
  final String day;
  final DayAudio? local;
  final CloudDayItem? cloud;

  /// Some of the phone's audio for this day is not on the server yet.
  final bool waitingUpload;
  const DayRow(this.day, this.local, this.cloud, this.waitingUpload);
}

/// Sends recordings to the web backend and keeps the server's days and
/// summaries on the phone.
///
/// A pass: read new index lines into the [DayCatalog], cut every changed
/// hour of audio into pieces (in a background isolate) and upload the
/// settled ones newest day first, then fetch the day list and the days whose
/// summaries changed. Runs every [interval], on [syncNow], and again soon
/// after a pass that stopped early with work left.
///
/// Uploads wait while the pendant's backlog downloads: that audio lands in
/// the same hours, and BLE gets the phone's full attention.
class SyncService {
  final Directory baseDir;
  final CaptureSettings settings;
  final bool Function() offloadRunning;
  final ChunkerConfig config;
  final Duration interval;

  /// Longest a pass uploads before letting the phone breathe.
  final Duration passBudget;
  final http.Client? _httpClient;

  /// The app's log lines for the server (sent after every pass, and soon
  /// after an error line).
  final LogOutbox? logs;

  /// How long after an error line its log goes up (if no pass sends it first).
  final Duration errorLogDelay;

  /// "Sync now" sends pieces that ended this long ago (passes on the timer
  /// wait for [ChunkerConfig.settleMs]).
  final Duration manualSettle;

  /// After uploads or a "Sync now", how often the day list is fetched again
  /// while the server is still transcribing or summarizing, and for how long.
  final Duration processingPoll;
  final Duration processingPollFor;

  final ValueNotifier<SyncStatus> status = ValueNotifier(const SyncStatus(message: 'Starting'));

  /// Goes up whenever the days data changed (local or from the server).
  final ValueNotifier<int> revision = ValueNotifier(0);

  DayCatalog? _catalog;
  SyncLedger? _ledger;
  CloudDayList? _cloudList;
  final Map<String, CloudDay> _days = {};
  Timer? _timer;
  Timer? _soon;
  Timer? _logSoon;
  bool _manualWanted = false;
  DateTime? _pollUntil;
  Future<void>? _current;
  bool _again = false;
  bool _stopped = false;

  SyncService({
    required this.baseDir,
    required this.settings,
    required this.offloadRunning,
    this.config = const ChunkerConfig(),
    this.interval = const Duration(minutes: 5),
    this.passBudget = const Duration(minutes: 4),
    http.Client? httpClient,
    this.logs,
    this.errorLogDelay = const Duration(seconds: 30),
    this.manualSettle = const Duration(seconds: 15),
    this.processingPoll = const Duration(seconds: 30),
    this.processingPollFor = const Duration(minutes: 10),
  }) : _httpClient = httpClient { // ignore: prefer_initializing_formals
    logs?.onError = _sendLogsSoon;
  }

  Directory get _cloudDir => Directory(p.join(baseDir.path, 'cloud'));
  File get _listFile => File(p.join(_cloudDir.path, 'days.json'));
  File _dayFile(String day) => File(p.join(_cloudDir.path, 'days', '$day.json'));

  ServerLink? get server => settings.server;

  /// Loads the catalog, ledger and cached days (no network, no timers).
  Future<void> load() async {
    _catalog = await DayCatalog.load(baseDir);
    _ledger = await SyncLedger.load(baseDir);
    _cloudList = await _readJson(_listFile, CloudDayList.fromJson);
    revision.value++;
  }

  /// [load], then sync now and every [interval].
  Future<void> start() async {
    await load();
    _timer = Timer.periodic(interval, (_) => syncNow(manual: false));
    _soon = Timer(const Duration(seconds: 3), () => syncNow(manual: false));
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _soon?.cancel();
    _logSoon?.cancel();
  }

  /// Runs a pass now (or right after the one running). Never throws: errors
  /// go to [status] and the log. [manual] (the buttons): also send audio that
  /// is only seconds old, and follow the server's processing closely for a
  /// while.
  Future<void> syncNow({bool manual = true}) {
    if (manual) _manualWanted = true;
    if (_current != null) {
      _again = true;
      return _current!;
    }
    return _current = _runPasses().whenComplete(() => _current = null);
  }

  Future<void> _runPasses() async {
    do {
      _again = false;
      final manual = _manualWanted;
      _manualWanted = false;
      final next = await _pass(manual: manual);
      if (next != null && !_stopped) {
        _soon?.cancel();
        _soon = Timer(next, () => syncNow(manual: false));
      }
    } while (_again && !_stopped);
  }

  /// Saves a new connection code (null removes it) and syncs. A different
  /// server than the one uploaded to so far starts the upload ledger and
  /// the cached days over (a new token for the same server keeps them).
  Future<void> setServer(ServerLink? link) async {
    settings.server = link;
    await settings.save();
    await _current;
    final ledger = _ledger;
    if (link != null && ledger != null && ledger.server != null && ledger.server != link.base.toString()) {
      Logger.info('SyncService: server changed from ${ledger.server} to ${link.base}; starting the upload ledger over');
      try {
        final state = File(p.join(baseDir.path, 'sync', 'state.json'));
        if (await state.exists()) await state.delete();
        if (await _cloudDir.exists()) await _cloudDir.delete(recursive: true);
      } catch (e, st) {
        Logger.error('SyncService: clearing the old server\'s state failed: $e\n$st');
      }
      _ledger = await SyncLedger.load(baseDir);
      _cloudList = null;
      _days.clear();
      revision.value++;
    }
    if (link != null) unawaited(syncNow());
  }

  /// The phone's days and the server's, newest first.
  List<DayRow> get days {
    final catalog = _catalog;
    final ledger = _ledger;
    final local = {for (final d in catalog?.days ?? const <DayAudio>[]) d.day: d};
    final cloud = {for (final d in _cloudList?.days ?? const <CloudDayItem>[]) d.day: d};
    final keys = {...local.keys, ...cloud.keys}.toList()..sort((a, b) => b.compareTo(a));
    return [
      for (final k in keys)
        DayRow(
          k,
          local[k],
          cloud[k],
          local[k] != null &&
              catalog != null &&
              ledger != null &&
              windowsOf(local[k]!).any((w) => ledger.windowVersions(w.key) != w.versions(catalog)),
        ),
    ];
  }

  /// The server's time zone for days (from the last day list).
  String? get serverTimezone => _cloudList?.timezone;

  /// The last copy of [day] from the server, from memory or disk.
  Future<CloudDay?> cachedDay(String day) async {
    final hit = _days[day];
    if (hit != null) return hit;
    final d = await _readJson(_dayFile(day), CloudDay.fromJson);
    if (d != null) _days[day] = d;
    return d;
  }

  /// Fetches [day] from the server (null: the server has no audio for it).
  Future<CloudDay?> fetchDay(String day) async {
    final api = _api();
    if (api == null) throw const ApiException(null, 'no server set (Settings → Server)');
    try {
      final j = await api.getDay(day);
      if (j == null) return null;
      final d = CloudDay.fromJson(j);
      _days[day] = d;
      await _writeJson(_dayFile(day), j);
      revision.value++;
      return d;
    } finally {
      api.close();
    }
  }

  Future<void> summarizeDay(String day) async {
    final api = _api();
    if (api == null) throw const ApiException(null, 'no server set (Settings → Server)');
    try {
      await api.summarizeDay(day);
    } finally {
      api.close();
    }
  }

  PendaltApi? _api() {
    final link = settings.server;
    if (link == null) return null;
    return PendaltApi(link, client: _httpClient == null ? null : _NoClose(_httpClient));
  }

  /// One pass. Returns when to run the next one, if sooner than [interval].
  Future<Duration?> _pass({bool manual = false}) async {
    final catalog = _catalog, ledger = _ledger;
    if (catalog == null || ledger == null) return null;
    if (manual) _pollUntil = DateTime.now().add(processingPollFor);
    final cfg = manual ? config.withSettle(manualSettle.inMilliseconds) : config;
    status.value = status.value.copyWith(running: true, message: 'Reading recordings', clearProgress: true);
    Duration? next;
    PendaltApi? api;
    try {
      if ((await catalog.refresh()).isNotEmpty) revision.value++;
      api = _api();
      if (api == null) {
        status.value = status.value.copyWith(
            running: false, message: 'Not connected to a server (Settings → Server)', pendingWindows: _pending().length);
        return null;
      }
      final base = settings.server!.base.toString();
      if (ledger.server != base) {
        ledger.server = base;
        await ledger.save();
      }

      final pending = _pending();
      var uploaded = 0;
      var waitingForDownload = false;
      if (pending.isNotEmpty && offloadRunning()) {
        waitingForDownload = true;
        Logger.info('SyncService: ${pending.length} hours to upload; waiting for the backlog download to finish');
      } else {
        final deadline = DateTime.now().add(passBudget);
        final total = pending.length;
        for (var i = 0; i < total; i++) {
          if (_stopped) break;
          if (offloadRunning()) {
            waitingForDownload = true;
            break;
          }
          if (DateTime.now().isAfter(deadline)) {
            next = const Duration(seconds: 15);
            break;
          }
          final w = pending[i];
          final hour = DateTime.fromMillisecondsSinceEpoch(w.fromMs);
          final what = '${w.day} ${hour.hour.toString().padLeft(2, '0')}:00';
          void show(int piece, int pieces) => status.value = status.value.copyWith(
                message: pieces == 0 ? 'Checking $what' : 'Uploading $what, piece ${piece + 1} of $pieces',
                pendingWindows: total - i,
                progress: (i + (pieces == 0 ? 0 : piece / pieces)) / total,
              );
          show(0, 0);
          uploaded += await _uploadWindow(api, catalog, ledger, w, cfg, show);
        }
        if (uploaded > 0) revision.value++;
      }
      if (waitingForDownload) {
        // Check again soon; a "Sync now" waiting here stays one.
        next = manual ? const Duration(seconds: 15) : const Duration(minutes: 1);
        if (manual) _manualWanted = true;
      }
      if (uploaded > 0) _pollUntil = DateTime.now().add(processingPollFor);

      status.value = status.value.copyWith(message: 'Fetching days', clearProgress: true);
      await _refreshCloud(api);
      final left = _pending().length;
      final processing = _cloudList?.days.any((d) => d.status == 'transcribing' || d.status == 'summarizing') ?? false;
      final until = _pollUntil;
      if (processing && until != null && DateTime.now().isBefore(until) && (next == null || next > processingPoll)) {
        next = processingPoll;
      }
      status.value = SyncStatus(
        message: waitingForDownload
            ? 'Waiting for the pendant\'s download to finish; $left hours to upload'
            : left == 0
                ? processing
                    ? 'Uploaded; the server is processing'
                    : 'Up to date'
                : next != null
                    ? '$left hours still to upload'
                    : 'Up to date (the latest audio goes up once it is a few minutes old)',
        lastSync: DateTime.now(),
        pendingWindows: left,
      );
    } on ApiException catch (e) {
      Logger.warning('SyncService: sync stopped: $e');
      status.value = status.value.copyWith(
        running: false,
        message: e.unauthorized ? 'The server refused the token: paste a new connection code' : 'Sync failed; retrying later',
        error: e.toString(),
        clearProgress: true,
      );
      next = null; // the next regular pass retries
    } catch (e, st) {
      Logger.error('SyncService: sync pass failed: $e\n$st');
      status.value = status.value.copyWith(running: false, message: 'Sync failed; retrying later', error: '$e', clearProgress: true);
    } finally {
      if (api != null) await _sendLogs(api);
      api?.close();
    }
    return next;
  }

  /// About this app, sent with its log lines.
  static final Map<String, Object?> _appInfo = {
    'build': pendaltBuild,
    'mode': kReleaseMode ? 'release' : kProfileMode ? 'profile' : 'debug',
    'os': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
  };

  /// Sends the waiting log lines. Never throws; a failure only waits for the
  /// next pass (logged at debug level, which stays on the phone).
  Future<void> _sendLogs(PendaltApi api) async {
    final box = logs;
    if (box == null || (box.pending == 0 && box.dropped == 0)) return;
    try {
      await box.send(api, app: _appInfo);
    } on ApiException catch (e) {
      Logger.debug('SyncService: sending ${box.pending} log lines failed: $e');
    } catch (e, st) {
      Logger.debug('SyncService: sending log lines failed: $e\n$st');
    }
  }

  void _sendLogsSoon() {
    if (_stopped || _logSoon != null || settings.server == null) return;
    _logSoon = Timer(errorLogDelay, () async {
      _logSoon = null;
      final api = _api();
      if (api == null) return;
      try {
        await _sendLogs(api);
      } finally {
        api.close();
      }
    });
  }

  /// Windows whose audio changed since they were last finished, newest first.
  List<SyncWindow> _pending() {
    final catalog = _catalog, ledger = _ledger;
    if (catalog == null || ledger == null) return const [];
    final out = <SyncWindow>[];
    for (final d in catalog.days) {
      for (final w in windowsOf(d)) {
        if (ledger.windowVersions(w.key) != w.versions(catalog)) out.add(w);
      }
    }
    out.sort((a, b) => b.fromMs.compareTo(a.fromMs));
    return out;
  }

  /// Cuts one window and uploads its new settled pieces. Returns how many
  /// went up. Throws [ApiException] when the server can't be reached or
  /// fails; pieces it refuses for good are logged and skipped.
  Future<int> _uploadWindow(PendaltApi api, DayCatalog catalog, SyncLedger ledger, SyncWindow w, ChunkerConfig config,
      void Function(int piece, int pieces) progress) async {
    final versions = w.versions(catalog);
    final dayStart = dayStartMs(w.day), dayEnd = dayEndMs(w.day);
    final loadFrom = w.fromMs - config.lookbackMs < dayStart ? dayStart : w.fromMs - config.lookbackMs;
    final loadTo = w.toMs + config.lookaheadMs > dayEnd ? dayEnd : w.toMs + config.lookaheadMs;
    final job = WindowJob(w, dayStart, dayEnd, catalog.slices(w.day, loadFrom, loadTo), ledger.doneBetween(loadFrom, loadTo),
        DateTime.now().millisecondsSinceEpoch, config);
    final prepared = await Isolate.run(() => prepareWindow(job));
    if (prepared.invalidPackets > 0 || prepared.skippedIndexLines > 0) {
      Logger.warning('SyncService: $w: ${prepared.invalidPackets} invalid Opus packets and '
          '${prepared.skippedIndexLines} unusable index lines left out');
    }
    var sent = 0;
    try {
      for (final (i, c) in prepared.toUpload.indexed) {
        progress(i, prepared.toUpload.length);
        try {
          final r = await api.uploadChunk(
              startMs: c.key.startMs, endMs: c.key.endMs, frames: c.key.frames, audioMs: c.audioMs, ogg: c.ogg);
          ledger.recordUpload(c.key);
          sent++;
          Logger.info('SyncService: uploaded $w piece ${c.key} (${c.ogg.length} B, ${c.audioMs} ms): '
              '${r.status}${r.replaced > 0 ? ', replaced ${r.replaced}' : ''}');
        } on ApiException catch (e) {
          if (!e.rejected) rethrow;
          ledger.recordRejected(c.key, e.message);
          Logger.error('SyncService: the server refused $w piece ${c.key}: $e (skipped for good)');
        }
      }
      if (prepared.unsettled == 0) ledger.setWindowVersions(w.key, versions);
    } finally {
      await ledger.save();
    }
    return sent;
  }

  Future<void> _refreshCloud(PendaltApi api) async {
    final j = await api.listDays();
    final list = CloudDayList.fromJson(j);
    _cloudList = list;
    await _writeJson(_listFile, j);
    revision.value++;
    // Keep the newest changed days on the phone, a few per pass.
    var fetched = 0;
    for (final item in list.days) {
      if (fetched >= 8) break;
      final cached = await cachedDay(item.day);
      if (cached != null && cached.updatedAt == item.updatedAt && cached.status == item.status) continue;
      final dj = await api.getDay(item.day);
      fetched++;
      if (dj == null) continue;
      _days[item.day] = CloudDay.fromJson(dj);
      await _writeJson(_dayFile(item.day), dj);
    }
    if (fetched > 0) revision.value++;
  }

  static Future<T?> _readJson<T>(File f, T Function(Map<String, dynamic>) parse) async {
    try {
      if (!await f.exists()) return null;
      final j = jsonDecode(await f.readAsString());
      return j is Map<String, dynamic> ? parse(j) : null;
    } catch (e) {
      Logger.warning('SyncService: cached ${f.path} unreadable ($e); fetching it again');
      return null;
    }
  }

  static Future<void> _writeJson(File f, Map<String, dynamic> j) async {
    final tmp = File('${f.path}.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(jsonEncode(j), flush: true);
    await tmp.rename(f.path);
  }

  void dispose() {
    stop();
    logs?.onError = null;
    status.dispose();
    revision.dispose();
  }
}

/// Lets tests pass one client to many short-lived [PendaltApi]s.
class _NoClose extends http.BaseClient {
  final http.Client inner;
  _NoClose(this.inner);
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => inner.send(request);
  @override
  void close() {}
}
