import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as pkg;
import 'package:pendant_lifelog/ble/ble_logging.dart';

void main() {
  test('capture-path logger logs in release builds too (not DevelopmentFilter)', () {
    // DevelopmentFilter only logs while asserts are on, so it would pass this
    // test in `flutter test` yet log nothing on the phone. Pin the type.
    expect(bleLogFilter, isA<pkg.ProductionFilter>());
    expect(bleLogFilter, isNot(isA<pkg.DevelopmentFilter>()));

    Logger.info('ble_logging_test: initialising the capture logger');
    expect(bleLogFilter.shouldLog(pkg.LogEvent(pkg.Level.debug, 'x')), isTrue);
    expect(bleLogFilter.shouldLog(pkg.LogEvent(pkg.Level.error, 'x')), isTrue);
  });

  group('CaptureLog (on-phone log without adb)', () {
    late Directory tmp;
    setUp(() async {
      CaptureLog.instance.detach();
      tmp = await Directory.systemTemp.createTemp('pendalt_log');
    });
    tearDown(() async {
      CaptureLog.instance.detach();
      await tmp.delete(recursive: true);
    });

    test('keeps recent lines and writes them, plus later lines, to a per-day file', () {
      Logger.info('before attach');
      CaptureLog.instance.attachFile(tmp);
      Logger.warning('after attach');
      DebugLogManager.logEvent('limitless_storage_status', {'freePages': 3});

      final recent = CaptureLog.instance.recentLines();
      expect(recent.any((l) => l.contains('before attach')), isTrue);
      expect(recent.last, contains('event:limitless_storage_status {freePages: 3}'));

      final path = CaptureLog.instance.currentFilePath!;
      expect(path, matches(RegExp(r'capture-\d{4}-\d{2}-\d{2}\.log$')));
      final text = File(path).readAsStringSync();
      expect(text.indexOf('before attach'), lessThan(text.indexOf('after attach')));
      expect(text, contains('[W]'));
      expect(CaptureLog.instance.logFiles().map((f) => f.path), [path]);
    });

    test('the in-memory buffer is bounded', () {
      for (var i = 0; i < CaptureLog.recentCapacity + 50; i++) {
        Logger.debug('line $i');
      }
      final recent = CaptureLog.instance.recentLines();
      expect(recent.length, CaptureLog.recentCapacity);
      expect(recent.last, contains('line ${CaptureLog.recentCapacity + 49}'));
    });

    test('old log files are removed on attach; other files are left alone', () {
      final old = File('${tmp.path}/capture-2020-01-01.log')..writeAsStringSync('old');
      old.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 30)));
      final keep = File('${tmp.path}/notes.txt')..writeAsStringSync('x');
      CaptureLog.instance.attachFile(tmp);
      expect(old.existsSync(), isFalse);
      expect(keep.existsSync(), isTrue);
    });
  });
}
