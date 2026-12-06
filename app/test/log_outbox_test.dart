import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pendant_lifelog/api/pendalt_api.dart';
import 'package:pendant_lifelog/ble/ble_logging.dart';
import 'package:pendant_lifelog/sync/log_outbox.dart';

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('pendalt_logs'));
  tearDown(() async => tmp.delete(recursive: true));

  final link = ServerLink.parse('https://pendalt.example.app#pdt_${'a' * 24}')!;
  LogRecord line(String level, String msg) => LogRecord(DateTime.now(), level, msg);

  test('collects info and above from the app log (with errors and stacks) and keeps them across a restart', () async {
    final box = await LogOutbox.load(tmp);
    var errors = 0;
    box.onError = () => errors++;
    box.attach();
    Logger.debug('per-frame detail');
    DebugLogManager.logEvent('limitless_diagnostic_page_skipped', {'index': 1}); // stays on the phone
    Logger.info('RecordingController: reconnected');
    Logger.warning('FBP: link lost');
    DebugLogManager.logError(StateError('boom'), StackTrace.current, 'Limitless: write failed');
    box.detach();
    Logger.info('after detach');

    expect(box.pending, 3);
    expect(errors, 1);
    await box.save();
    final again = await LogOutbox.load(tmp);
    expect(again.pending, 3);

    final sent = <Map<String, dynamic>>[];
    final api = PendaltApi(link, client: MockClient((r) async {
      expect(r.url.path, '/api/v1/logs');
      expect(r.headers['Authorization'], 'Bearer ${link.token}');
      sent.add(jsonDecode(r.body) as Map<String, dynamic>);
      return http.Response(jsonEncode({'stored': 3}), 200);
    }));
    expect(await again.send(api, app: {'build': 'abc'}), 3);
    final entries = sent.single['entries'] as List;
    expect([for (final e in entries) e['level']], ['info', 'warning', 'error']);
    expect(entries[2]['message'], allOf(contains('Limitless: write failed'), contains('ERROR: Bad state: boom'), contains('log_outbox_test.dart')));
    expect(sent.single['app'], {'build': 'abc'});
    expect((await LogOutbox.load(tmp)).pending, 0); // saved after the send
  });

  test('over the cap the oldest go; the next send says how many, in batches the server takes', () async {
    final box = await LogOutbox.load(tmp);
    for (var i = 0; i < LogOutbox.capacity + 5; i++) {
      box.add(line('info', 'line $i'));
    }
    expect(box.pending, LogOutbox.capacity);
    expect(box.dropped, 5);

    final batches = <List<dynamic>>[];
    final api = PendaltApi(link, client: MockClient((r) async {
      batches.add((jsonDecode(r.body) as Map<String, dynamic>)['entries'] as List);
      return http.Response(jsonEncode({'stored': batches.last.length}), 200);
    }));
    expect(await box.send(api), LogOutbox.capacity);
    expect(batches.first.first['message'], contains('5 older log lines were dropped'));
    expect(batches.first[1]['message'], 'line 5');
    expect(batches.every((b) => b.length <= LogOutbox.batchLines), isTrue);
    expect(batches.expand((b) => b).length, LogOutbox.capacity + 1);
    expect(box.pending, 0);
    expect(box.dropped, 0);
  });

  test('lines logged during a send stay; a failed send keeps everything', () async {
    final box = await LogOutbox.load(tmp);
    box.add(line('info', 'one'));
    box.add(line('warning', 'two'));

    final failing = PendaltApi(link, client: MockClient((r) async => http.Response(jsonEncode({'error': 'down'}), 500)));
    await expectLater(box.send(failing), throwsA(isA<ApiException>()));
    expect(box.pending, 2);

    final api = PendaltApi(link, client: MockClient((r) async {
      box.add(line('error', 'logged while sending'));
      return http.Response(jsonEncode({'stored': 2}), 200);
    }));
    // A line logged during a send waits for the next one.
    expect(await box.send(api), 2);
    expect(box.pending, 1);
    expect(await box.send(api), 1);
    expect(box.pending, 1);
  });

  test('long messages are clipped', () async {
    final box = await LogOutbox.load(tmp);
    box.add(line('error', 'x' * 10000));
    String? message;
    final api = PendaltApi(link, client: MockClient((r) async {
      message = ((jsonDecode(r.body) as Map)['entries'] as List).single['message'] as String;
      return http.Response(jsonEncode({'stored': 1}), 200);
    }));
    await box.send(api);
    expect(message, hasLength(LogOutbox.maxMessage));
  });
}
