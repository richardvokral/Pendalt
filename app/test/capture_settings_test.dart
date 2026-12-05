import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/capture_settings.dart';

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('pendalt_settings'));
  tearDown(() async => tmp.delete(recursive: true));

  test('auto-offload is off until switched on, and the choice is kept', () async {
    final s = await CaptureSettings.load(tmp);
    expect(s.autoOffload, isFalse);
    s.autoOffload = true;
    await s.save();
    expect((await CaptureSettings.load(tmp)).autoOffload, isTrue);
    expect(File('${tmp.path}/settings.json.tmp').existsSync(), isFalse);
  });

  test('a damaged settings file falls back to the safe defaults', () async {
    File('${tmp.path}/settings.json').writeAsStringSync('{"autoOff');
    expect((await CaptureSettings.load(tmp)).autoOffload, isFalse);
    File('${tmp.path}/settings.json').writeAsStringSync('[1,2]');
    expect((await CaptureSettings.load(tmp)).autoOffload, isFalse);
  });
}
