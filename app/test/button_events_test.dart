import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pendant_lifelog/ble/button_events.dart';
import 'package:pendant_lifelog/recording/button_marks.dart';

/// An RX notification as Omi's `_parseBlePacket` reads it (index, seq,
/// fragment count, then the payload field 0x22), carrying a button status
/// message (0x42) with event [event].
List<int> buttonPacket(int event) => [0x08, 0x05, 0x10, 0x00, 0x18, 0x01, 0x22, 0x04, 0x42, 0x02, 0x08, event];

void main() {
  group('parseButtonEvent (Omi\'s checks, every event kept)', () {
    test('reads short, long and double presses and event 4', () {
      expect(parseButtonEvent(buttonPacket(1)), PendantButtonEvent.shortPress);
      expect(parseButtonEvent(buttonPacket(2)), PendantButtonEvent.longPress);
      expect(parseButtonEvent(buttonPacket(3)), PendantButtonEvent.doublePress);
      expect(parseButtonEvent(buttonPacket(4)), PendantButtonEvent.unnamed4);
    });

    test('"not pressed" and unknown event numbers are no event', () {
      expect(parseButtonEvent(buttonPacket(0)), isNull);
      expect(parseButtonEvent(buttonPacket(5)), isNull);
    });

    test('other messages are not button events', () {
      // Same packet, but the payload is not the button status message.
      final audio = buttonPacket(1)..[8] = 0x12;
      expect(parseButtonEvent(audio), isNull);
      expect(parseButtonEvent(buttonPacket(1).sublist(0, 9)), isNull, reason: 'under 10 bytes');
      final truncated = buttonPacket(1)..[7] = 0x20; // says the payload is longer than the packet
      expect(parseButtonEvent(truncated), isNull);
    });

    test('never throws on arbitrary bytes', () {
      final rnd = Random(7);
      for (var i = 0; i < 20000; i++) {
        final data = List<int>.generate(rnd.nextInt(60), (_) => rnd.nextInt(256));
        // Plant the markers now and then so the deeper checks run too.
        if (data.length > 12 && rnd.nextBool()) {
          data[rnd.nextInt(4)] = 0x22;
          data[rnd.nextInt(4) + 5] = 0x42;
        }
        expect(() => parseButtonEvent(data), returnsNormally);
      }
    });
  });

  group('ButtonMarks', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('marks'));
    tearDown(() async => tmp.delete(recursive: true));

    test('keeps each press in its local day\'s file, in order', () async {
      final marks = ButtonMarks(tmp);
      final day1 = DateTime(2026, 12, 6, 23, 59, 58).millisecondsSinceEpoch;
      final day2 = DateTime(2026, 12, 7, 0, 0, 3).millisecondsSinceEpoch;
      await Future.wait([
        marks.add(ButtonMark(day1, PendantButtonEvent.shortPress)),
        marks.add(ButtonMark(day1 + 1000, PendantButtonEvent.doublePress)),
        marks.add(ButtonMark(day2, PendantButtonEvent.longPress)),
      ]);

      expect(await marks.forDay('2026-12-06'), [
        ButtonMark(day1, PendantButtonEvent.shortPress),
        ButtonMark(day1 + 1000, PendantButtonEvent.doublePress),
      ]);
      expect(await marks.forDay('2026-12-07'), [ButtonMark(day2, PendantButtonEvent.longPress)]);
      expect(await marks.forDay('2026-12-08'), isEmpty);
    });

    test('skips unreadable lines', () async {
      final marks = ButtonMarks(tmp);
      final at = DateTime(2026, 12, 6, 12).millisecondsSinceEpoch;
      await marks.add(ButtonMark(at, PendantButtonEvent.shortPress));
      await File(p.join(tmp.path, 'marks', '2026-12-06.jsonl'))
          .writeAsString('not json\n[1]\n{"at": 5, "event": 9}\n', mode: FileMode.append);
      await marks.add(ButtonMark(at + 1, PendantButtonEvent.shortPress));

      expect((await marks.forDay('2026-12-06')).map((m) => m.atMs), [at, at + 1]);
    });
  });
}
