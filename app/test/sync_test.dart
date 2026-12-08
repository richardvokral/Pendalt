import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pendant_lifelog/api/pendalt_api.dart';
import 'package:pendant_lifelog/ble/ble_logging.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/capture_settings.dart';
import 'package:pendant_lifelog/recording/recording_store.dart';
import 'package:pendant_lifelog/sync/chunker.dart';
import 'package:pendant_lifelog/sync/day_catalog.dart';
import 'package:pendant_lifelog/sync/log_outbox.dart';
import 'package:pendant_lifelog/sync/sync_ledger.dart';
import 'package:pendant_lifelog/sync/sync_service.dart';

AudioFrame f(int ts, {FrameSource src = FrameSource.live}) => AudioFrame(
      timestampMs: ts,
      bytes: Uint8List.fromList([0xb8, ts & 0xff, (ts >> 8) & 0xff]),
      source: src,
      id: '${src.name}$ts',
    );

List<AudioFrame> speech(int from, int ms, {FrameSource src = FrameSource.live}) =>
    [for (var t = from; t < from + ms; t += 20) f(t, src: src)];

final token = 'pdt_${'a' * 24}';

/// The server's chunk rules (web/src/lib/chunks.ts): same times + bytes →
/// exists; an upload replaces every chunk overlapping it.
class FakeServer {
  final List<Map<String, int>> chunks = [];
  final List<String> requests = [];
  int uploads = 0;
  String? failWith; // 'network' | 'unauthorized'
  final List<Map<String, dynamic>> logBatches = [];
  bool failLogs = false;
  String listStatus = 'done';
  int listChunks = 1, listTranscribed = 1;

  /// The day list says when to come back ([nextCheckAt]; [checkNow]: working
  /// now). False: an older server without it.
  bool tellsWhen = true;
  int? nextCheckAt;
  bool checkNow = false;

  /// Bumped to show progress in the day list.
  int listVersion = 1;

  int get dayLists => requests.where((r) => r == 'GET /api/v1/days').length;
  bool Function(int startMs)? reject;

  int get frames => chunks.fold(0, (n, c) => n + c['frames']!);

  Future<http.Response> handle(http.Request r) async {
    requests.add('${r.method} ${r.url.path}');
    if (failWith == 'network') throw const SocketException('offline');
    if (r.headers['Authorization'] != 'Bearer $token' || failWith == 'unauthorized') {
      return http.Response(jsonEncode({'error': 'invalid or revoked token'}), 401);
    }
    final path = r.url.path;
    if (r.method == 'POST' && path == '/api/v1/chunks') {
      expect(ascii.decode(r.bodyBytes.sublist(0, 4)), 'OggS');
      expect(r.headers['Content-Type'], startsWith('audio/ogg'));
      final q = r.url.queryParameters.map((k, v) => MapEntry(k, int.parse(v)));
      if (reject?.call(q['startMs']!) == true) return http.Response(jsonEncode({'error': 'bad chunk'}), 400);
      uploads++;
      final same = chunks.any((c) => c['startMs'] == q['startMs'] && c['endMs'] == q['endMs'] && c['frames'] == q['frames']);
      if (same) return http.Response(jsonEncode({'id': 'x', 'status': 'exists', 'day': 'd', 'replaced': 0}), 200);
      final before = chunks.length;
      chunks.removeWhere((c) => c['startMs']! < q['endMs']! && c['endMs']! > q['startMs']!);
      chunks.add(q);
      return http.Response(
          jsonEncode({'id': 'c${chunks.length}', 'status': 'new', 'day': 'd', 'replaced': before - chunks.length + 1}), 201);
    }
    if (r.method == 'GET' && path == '/api/v1/days') {
      return http.Response(
          jsonEncode({
            'timezone': 'Europe/Prague',
            'days': [
              {'day': '2026-12-01', 'title': 'Planning day', 'status': listStatus, 'audioMs': 1000, 'chunkCount': 1, 'conversationCount': 1, 'startMs': 1, 'endMs': 2, 'updatedAt': 'u1#$listVersion',
               'chunks': {'total': listChunks, 'transcribed': listTranscribed, 'pending': listChunks - listTranscribed, 'failed': 0}},
            ],
            if (tellsWhen) 'nextCheckAt': checkNow ? DateTime.now().millisecondsSinceEpoch : nextCheckAt,
          }),
          200);
    }
    if (r.method == 'GET' && path == '/api/v1/days/2026-12-01') {
      return http.Response(
          jsonEncode({
            'day': '2026-12-01', 'title': 'Planning day', 'status': 'done', 'audioMs': 1000, 'chunkCount': 1,
            'conversationCount': 1, 'startMs': 1, 'endMs': 2, 'updatedAt': 'u1#1', 'timezone': 'Europe/Prague',
            'summary': '- Agreed on the plan', 'stale': false, 'model': 'm', 'error': null,
            'chunks': {'total': 1, 'transcribed': 1, 'pending': 0, 'failed': 0},
            'conversations': [
              {'id': 'k', 'startMs': 1, 'endMs': 2, 'title': 'Standup', 'summary': 'Short.', 'status': 'done', 'stale': false,
               'provider': 'openai', 'model': 'm', 'error': null,
               'transcript': [{'startMs': 1, 'endMs': 2, 'text': 'Ahoj', 'status': 'done'}]},
            ],
          }),
          200);
    }
    if (r.method == 'GET' && path.startsWith('/api/v1/days/')) return http.Response(jsonEncode({'error': 'no audio'}), 404);
    if (r.method == 'POST' && path.endsWith('/summarize')) return http.Response(jsonEncode({'ok': true}), 202);
    if (r.method == 'POST' && path == '/api/v1/logs') {
      if (failLogs) return http.Response(jsonEncode({'error': 'server error'}), 500);
      final body = jsonDecode(r.body) as Map<String, dynamic>;
      logBatches.add(body);
      return http.Response(jsonEncode({'stored': (body['entries'] as List).length}), 200);
    }
    if (r.method == 'GET' && path == '/api/v1/ping') return http.Response(jsonEncode({'ok': true, 'device': 'Pixel'}), 200);
    return http.Response('not found', 404);
  }
}

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('pendalt_sync'));
  tearDown(() async => tmp.delete(recursive: true));

  // Three days ago, so all of it is settled and plausible.
  final when = DateTime.now().subtract(const Duration(days: 3));
  final day = RecordingStore.dayId(when);
  final t0 = DateTime(when.year, when.month, when.day, 10).millisecondsSinceEpoch;

  Future<void> record(String folder, List<AudioFrame> frames) async {
    final store = RecordingStore(tmp);
    await store.startSession(id: folder);
    for (final x in frames) {
      await store.append(x);
    }
    await store.close();
  }

  group('ServerLink', () {
    test('parses the admin\'s connection code', () {
      final link = ServerLink.parse('  https://pendalt.example.app#$token ')!;
      expect(link.base.toString(), 'https://pendalt.example.app');
      expect(link.token, token);
      expect(ServerLink.fromJson(link.toJson())!.base, link.base);
      expect(ServerLink.parse('http://localhost:3000/admin#$token')!.base.toString(), 'http://localhost:3000');
    });

    test('rejects what is not one', () {
      expect(ServerLink.parse('https://pendalt.example.app'), isNull);
      expect(ServerLink.parse('pendalt.example.app#$token'), isNull);
      expect(ServerLink.parse('https://pendalt.example.app#abc'), isNull);
      expect(ServerLink.parse('ftp://x#$token'), isNull);
    });
  });

  test('CaptureSettings keeps the pendant and the server', () async {
    final s = await CaptureSettings.load(tmp);
    expect((s.pendantId, s.server), (null, null));
    s
      ..pendantId = 'AA:BB'
      ..pendantName = 'Pendant'
      ..server = ServerLink.parse('https://x.example#$token')
      ..autoOffload = true;
    await s.save();
    final r = await CaptureSettings.load(tmp);
    expect((r.pendantId, r.pendantName, r.autoOffload, r.server?.token), ('AA:BB', 'Pendant', true, token));
    s.pendantId = null;
    await s.save();
    expect((await CaptureSettings.load(tmp)).pendantId, isNull);
  });

  group('DayCatalog', () {
    test('sorts audio into days by its own time, reads only new lines, versions what changed', () async {
      // Backlog from the day before, downloaded into today's folder.
      await record(day, [...speech(t0, 2000), ...speech(t0 - 86400000, 1000, src: FrameSource.backlog)]);
      final c = await DayCatalog.load(tmp);
      final changed = await c.refresh();
      expect(changed.length, 2);
      final days = c.days;
      final prev = RecordingStore.dayId(DateTime.fromMillisecondsSinceEpoch(t0 - 86400000));
      expect(days.map((d) => d.day), [day, prev]);
      expect(days.first.frames, 100);
      expect(days.first.firstMs, t0);
      expect(days.last.frames, 50);
      final hour = t0 ~/ hourMs;
      expect(c.version(day, hour), 1);

      expect(await c.refresh(), isEmpty);
      await record(day, speech(t0 + 2000, 1000));
      expect(await c.refresh(), {bucketKey(day, hour)});
      expect(c.version(day, hour), 2);
      expect(c.version(prev, (t0 - 86400000) ~/ hourMs), 1);

      // Survives a restart; slices cover the hour's lines.
      final again = await DayCatalog.load(tmp);
      expect(again.days.first.frames, 150);
      final slices = again.slices(day, t0, t0 + 10000);
      expect(slices.single.start, 0);
      final contents = await RecordingStore.readSession(RecordingSession.forDir(slices.single.sessionDir),
          fromMs: t0, toMs: t0 + 9999, indexStart: slices.single.start, indexEnd: slices.single.end);
      expect(contents.frames.length, 150);
    });
  });

  group('SyncLedger', () {
    test('an upload drops overlapping keys, like the server', () async {
      final l = await SyncLedger.load(tmp);
      l.recordUpload(const ChunkKey(0, 100, 5));
      l.recordUpload(const ChunkKey(100, 200, 5));
      l.recordUpload(const ChunkKey(50, 150, 5));
      expect(l.isDone(const ChunkKey(0, 100, 5)), isFalse);
      expect(l.isDone(const ChunkKey(50, 150, 5)), isTrue);
      l.recordRejected(const ChunkKey(300, 400, 1), 'bad chunk');
      l.setWindowVersions('w', '1,2,3');
      await l.save();
      final r = await SyncLedger.load(tmp);
      expect(r.doneCount, 2);
      expect(r.rejectedCount, 1);
      expect(r.windowVersions('w'), '1,2,3');
      expect(r.doneBetween(140, 350).length, 2);
    });
  });

  group('SyncService', () {
    late FakeServer server;
    late CaptureSettings settings;
    late SyncService sync;

    setUp(() async {
      server = FakeServer();
      settings = await CaptureSettings.load(tmp);
      settings.server = ServerLink.parse('https://pendalt.example.app#$token');
      sync = SyncService(
        baseDir: tmp,
        settings: settings,
        offloadRunning: () => false,
        httpClient: MockClient(server.handle),
      );
      await sync.load();
    });
    tearDown(() => sync.dispose());

    test("sends the app's log lines after a pass, and soon after an error line", () async {
      final box = await LogOutbox.load(tmp);
      final withLogs = SyncService(
        baseDir: tmp,
        settings: settings,
        offloadRunning: () => false,
        httpClient: MockClient(server.handle),
        logs: box,
        errorLogDelay: const Duration(milliseconds: 50),
        errorLogMinGap: Duration.zero,
      );
      addTearDown(withLogs.dispose);
      await withLogs.load();
      LogRecord line(String level, String msg) => LogRecord(DateTime.now(), level, msg);

      box.add(line('info', 'RecordingController: reconnected'));
      await withLogs.syncNow();
      expect(box.pending, 0);
      final first = server.logBatches.single;
      expect(first['app'], containsPair('build', 'local'));
      expect((first['entries'] as List).single, containsPair('message', 'RecordingController: reconnected'));

      // The server fails: the lines wait for the next pass.
      server.failLogs = true;
      box.add(line('warning', 'FBP: link lost'));
      await withLogs.syncNow();
      expect(box.pending, 1);
      expect(withLogs.status.value.error, isNull); // logs never fail a sync

      // An error line sends soon, without waiting for a pass.
      server.failLogs = false;
      box.add(line('error', 'Flutter error: boom'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(box.pending, 0);
      expect([for (final e in server.logBatches.last['entries'] as List) e['message']], ['FBP: link lost', 'Flutter error: boom']);
    });

    test('uploads every settled piece once; late backlog re-sends only the pieces around it', () async {
      // 25 minutes of talk with pauses, then more after a long silence.
      final live = [
        ...speech(t0, 8 * 60 * 1000),
        ...speech(t0 + 8 * 60 * 1000 + 5000, 12 * 60 * 1000),
        ...speech(t0 + 40 * 60 * 1000, 5 * 60 * 1000),
      ];
      await record(day, live);
      await sync.syncNow();
      expect(sync.status.value.error, isNull);
      expect(sync.status.value.message, 'Up to date');
      expect(server.frames, live.length);
      final first = server.uploads;
      expect(first, greaterThanOrEqualTo(3));

      // Nothing new: nothing sent.
      await sync.syncNow();
      expect(server.uploads, first);

      // The pendant's backlog for the silence (20–40 min) arrives later.
      final backlog = speech(t0 + 25 * 60 * 1000, 60 * 1000, src: FrameSource.backlog);
      await record(RecordingStore.dayId(DateTime.now()), backlog);
      await sync.syncNow();
      expect(server.uploads - first, lessThanOrEqualTo(3));
      expect(server.frames, live.length + backlog.length);
      final sorted = [...server.chunks]..sort((a, b) => a['startMs']!.compareTo(b['startMs']!));
      for (var i = 1; i < sorted.length; i++) {
        expect(sorted[i]['startMs'], greaterThanOrEqualTo(sorted[i - 1]['endMs']!));
      }

      // The server's day list and changed days are kept on the phone.
      final rows = sync.days;
      expect(rows.first.day, day);
      expect(rows.first.waitingUpload, isFalse);
      expect(rows.first.local!.frames, live.length + backlog.length);
      final cloudRow = rows.firstWhere((r) => r.day == '2026-12-01');
      expect(cloudRow.cloud!.title, 'Planning day');
      final cached = await sync.cachedDay('2026-12-01');
      expect(cached!.summary, '- Agreed on the plan');
      expect(cached.conversations.single.transcript.single.text, 'Ahoj');
    });

    test('live audio the backlog repeats is replaced, never sent twice', () async {
      final live = speech(t0, 3 * 60 * 1000);
      await record(day, live);
      await sync.syncNow();
      expect(server.frames, live.length);
      // The pendant's own copy, its clock 300 ms off.
      final copy = speech(t0 + 300, 3 * 60 * 1000, src: FrameSource.backlog);
      await record(RecordingStore.dayId(DateTime.now()), copy);
      await sync.syncNow();
      expect(server.frames, copy.length);
      expect(server.chunks.single['startMs'], t0 + 300);
    });

    test('a refused piece is not sent again; a network failure stops the pass and the next one catches up', () async {
      await record(day, [...speech(t0, 60000), ...speech(t0 + 10 * 60 * 1000, 60000)]);
      server.reject = (start) => start == t0;
      server.failWith = 'network';
      await sync.syncNow();
      expect(sync.status.value.error, contains('offline'));
      expect(server.uploads, 0);
      expect(sync.days.first.waitingUpload, isTrue);

      server.failWith = null;
      await sync.syncNow();
      expect(server.uploads, 1);
      expect(sync.status.value.error, isNull);
      await sync.syncNow();
      expect(server.uploads, 1);
      expect(server.requests.where((r) => r == 'POST /api/v1/chunks').length, 3); // 2 + nothing retried
    });

    test('a revoked token says so', () async {
      await record(day, speech(t0, 60000));
      server.failWith = 'unauthorized';
      await sync.syncNow();
      expect(sync.status.value.message, contains('token'));
    });

    test('the same server again keeps the ledger; a new server starts it over', () async {
      await record(day, speech(t0, 60000));
      await sync.syncNow();
      expect(server.uploads, 1);
      final same = sync.server;
      await sync.setServer(null);
      await sync.setServer(ServerLink.parse('${same!.base}#$token'));
      await sync.syncNow();
      expect(server.uploads, 1);
      await sync.setServer(ServerLink.parse('https://other.example.app#$token'));
      await sync.syncNow();
      expect(server.uploads, 2);
      expect(await sync.cachedDay('2026-12-01'), isNotNull); // fetched again from the new server
    });

    test('Sync now sends audio that is seconds old; the timer waits until it settles', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final fresh = speech(now - 80 * 1000, 60 * 1000); // ended 20 s ago
      await record(RecordingStore.dayId(DateTime.now()), fresh);
      final seen = <SyncStatus>[];
      sync.status.addListener(() => seen.add(sync.status.value));

      await sync.syncNow(manual: false);
      expect(server.uploads, 0);
      expect(sync.status.value.pendingWindows, greaterThan(0));

      await sync.syncNow(); // the button
      expect(server.frames, fresh.length);
      expect(sync.status.value.message, 'Up to date');
      expect(sync.status.value.progress, isNull);
      final progress = [for (final s in seen) if (s.progress != null) s.progress!];
      expect(progress, isNotEmpty);
      expect(progress.every((p) => p >= 0 && p < 1), isTrue);
      expect(seen.any((s) => s.message.startsWith('Uploading ') && s.line.endsWith('%')), isTrue);
    });

    test('after a Sync now the day list is fetched again while the server is transcribing', () async {
      final polling = SyncService(
        baseDir: tmp,
        settings: settings,
        offloadRunning: () => false,
        httpClient: MockClient(server.handle),
        processingPoll: const Duration(milliseconds: 50),
      );
      addTearDown(polling.dispose);
      await polling.load();
      server.listStatus = 'transcribing';
      server.listChunks = 4;
      server.listTranscribed = 1;
      server.checkNow = true;
      await polling.syncNow();
      final row = polling.days.firstWhere((r) => r.day == '2026-12-01');
      expect(row.cloud!.transcribedPercent, 25);
      expect(polling.status.value.message, 'Uploaded; the server is processing');

      server.listStatus = 'done';
      server.listTranscribed = 4;
      server.checkNow = false;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final lists = server.requests.where((r) => r == 'GET /api/v1/days').length;
      expect(lists, 2); // one poll saw "done", then it stopped
      expect(polling.days.firstWhere((r) => r.day == '2026-12-01').cloud!.transcribedPercent, isNull);
    });

    test('calls the server only with new audio, when asked, or at the time it gave', () async {
      await record(day, speech(t0, 60000));
      await sync.syncNow(manual: false);
      expect(server.requests, ['POST /api/v1/chunks', 'GET /api/v1/days', 'GET /api/v1/days/2026-12-01']);

      // Nothing new and nothing waiting on the server: the pass stays on the phone.
      server.requests.clear();
      await sync.syncNow(manual: false);
      await sync.syncNow(manual: false);
      expect(server.requests, isEmpty);
      expect(sync.status.value.message, 'Up to date');

      // The button always asks.
      await sync.syncNow();
      expect(server.requests, ['GET /api/v1/days']);

      // The server will have work shortly (a conversation closing): not before then, but then.
      server.nextCheckAt = DateTime.now().millisecondsSinceEpoch + 300;
      await sync.syncNow();
      server.requests.clear();
      await sync.syncNow(manual: false);
      expect(server.requests, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(server.requests, ['GET /api/v1/days']);
    });

    test('follows the server while it works, slower while nothing changes, and stops when it is done', () async {
      final following = SyncService(
        baseDir: tmp,
        settings: settings,
        offloadRunning: () => false,
        httpClient: MockClient(server.handle),
        followUp: const Duration(milliseconds: 30),
        maxFollowUp: const Duration(milliseconds: 120),
      );
      addTearDown(following.dispose);
      await following.load();
      server.checkNow = true; // stuck: "working", with no progress
      await following.syncNow(manual: false);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // 30, 60, 120, 120 ms apart: about 6, not the 17 a fixed 30 ms would make.
      expect(server.dayLists, inInclusiveRange(2, 8));

      // Done, nothing waits: at most the call already planned, then quiet.
      server.checkNow = false;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final settled = server.dayLists;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.dayLists, settled);
      expect(following.status.value.message, 'Up to date');
    });

    test('an older server without nextCheckAt is asked every pass, as before', () async {
      server.tellsWhen = false;
      await sync.syncNow(manual: false);
      await sync.syncNow(manual: false);
      expect(server.dayLists, 2);
    });

    test('log lines wait for a call made anyway; error lines go on their own, at most every errorLogMinGap', () async {
      final box = await LogOutbox.load(tmp);
      final withLogs = SyncService(
        baseDir: tmp,
        settings: settings,
        offloadRunning: () => false,
        httpClient: MockClient(server.handle),
        logs: box,
        errorLogDelay: const Duration(milliseconds: 20),
        errorLogMinGap: const Duration(milliseconds: 400),
      );
      addTearDown(withLogs.dispose);
      await withLogs.load();
      LogRecord line(String level, String msg) => LogRecord(DateTime.now(), level, msg);
      await withLogs.syncNow(manual: false); // first pass: learns the day list

      box.add(line('info', 'RecordingController: reconnected'));
      await withLogs.syncNow(manual: false); // nothing new: no call, the line waits
      expect(server.logBatches, isEmpty);
      expect(box.pending, 1);

      box.add(line('error', 'FBP: connect failed'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(server.logBatches, hasLength(1));
      expect(box.pending, 0);

      // The same error again soon after: it waits out the gap.
      box.add(line('error', 'FBP: connect failed'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(box.pending, 1);
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(box.pending, 0);
      expect(server.logBatches, hasLength(2));
    });

    test('asking for a day summary fetches the day list again while the server works on it', () async {
      final watching = SyncService(
        baseDir: tmp,
        settings: settings,
        offloadRunning: () => false,
        httpClient: MockClient(server.handle),
        processingPoll: const Duration(milliseconds: 50),
      );
      addTearDown(watching.dispose);
      await watching.load();
      await watching.syncNow(manual: false);
      expect(server.dayLists, 1);

      server.checkNow = true;
      await watching.summarizeDay('2026-12-01');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(server.dayLists, greaterThanOrEqualTo(2));
      server.checkNow = false;
      server.listVersion = 2;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final done = server.dayLists;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(server.dayLists, done);
    });

    test('no server: nothing is sent and the status says where to add it', () async {
      await sync.setServer(null);
      await record(day, speech(t0, 60000));
      await sync.syncNow();
      expect(server.requests, isEmpty);
      expect(sync.status.value.message, contains('Settings'));
      expect(sync.days.single.waitingUpload, isTrue);
    });
  });
}
