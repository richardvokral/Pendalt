import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/recording/audio_frame.dart';
import 'package:pendant_lifelog/recording/recording_store.dart';
import 'package:pendant_lifelog/recording/serial_queue.dart';

AudioFrame frame(int ts, List<int> bytes, {String? id, FrameSource src = FrameSource.live}) =>
    AudioFrame(timestampMs: ts, bytes: Uint8List.fromList(bytes), source: src, id: id ?? 'f$ts');

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('pendalt_store'));
  tearDown(() async => tmp.delete(recursive: true));

  Future<RecordingSession> write(String id, List<AudioFrame> frames) async {
    final store = RecordingStore(tmp);
    final s = await store.startSession(id: id);
    for (final f in frames) {
      await store.append(f);
    }
    await store.close();
    return s;
  }

  group('RecordingStore', () {
    test('dayId is the local calendar day, zero-padded', () {
      expect(RecordingStore.dayId(DateTime(2026, 1, 5, 23, 59)), '2026-01-05');
      expect(RecordingStore.dayId(DateTime(2026, 12, 4)), '2026-12-04');
    });

    test('default session id is today', () async {
      final store = RecordingStore(tmp);
      final s = await store.startSession();
      await store.close();
      expect(s.id, RecordingStore.dayId(DateTime.now()));
    });

    test('reopening a session appends: one file, correct offsets, nothing lost', () async {
      await write('day', [frame(1, [1, 2, 3]), frame(2, [4, 5])]);

      final store = RecordingStore(tmp);
      final s = await store.startSession(id: 'day');
      expect(store.bytesWritten, 5, reason: 'resumes at the end of audio.bin');
      await store.append(frame(3, [6, 7, 8, 9]));
      expect(store.bytesWritten, 9);
      await store.close();

      final c = await RecordingStore.readSession(s);
      expect([for (final f in c.frames) f.bytes.toList()], [
        [1, 2, 3],
        [4, 5],
        [6, 7, 8, 9],
      ]);
      expect([for (final f in c.frames) f.timestampMs], [1, 2, 3]);
      expect(c.skippedIndexLines, 0);
      expect(c.unindexedBytes, 0);
      expect(File(s.audioPath).lengthSync(), 9);
    });

    test('metadata round-trips (source, id, device session, sequence)', () async {
      final s = await write('meta', [
        AudioFrame(
            timestampMs: 10,
            bytes: Uint8List.fromList([9]),
            source: FrameSource.backlog,
            id: 'B7:1:2:3:0',
            sessionId: 7,
            sequence: 4),
      ]);
      final f = (await RecordingStore.loadFrames(s)).single;
      expect(f.source, FrameSource.backlog);
      expect(f.id, 'B7:1:2:3:0');
      expect(f.sessionId, 7);
      expect(f.sequence, 4);
    });

    test('a crash-truncated index line costs only that frame', () async {
      final s = await write('crash', [frame(1, [1]), frame(2, [2])]);
      // Simulate a crash mid index write: half a JSON line, no newline.
      File(s.indexPath).writeAsStringSync('{"o":2,"l":1,"t', mode: FileMode.append);

      final store = RecordingStore(tmp);
      await store.startSession(id: 'crash');
      await store.append(frame(3, [3]));
      await store.close();

      final c = await RecordingStore.readSession(s);
      expect([for (final f in c.frames) f.timestampMs], [1, 2, 3]);
      expect(c.skippedIndexLines, 1);
      expect(c.unindexedBytes, 0);
    });

    test('index lines outside audio.bin are skipped; unindexed audio is reported', () async {
      final s = await write('tail', [frame(1, [1, 1]), frame(2, [2, 2])]);
      File(s.indexPath).writeAsStringSync(
          '${jsonEncode({'o': 4, 'l': 50, 'ts': 3, 'src': 'live'})}\nnot json\n',
          mode: FileMode.append);
      File(s.audioPath).writeAsBytesSync([7, 7, 7], mode: FileMode.append);

      final c = await RecordingStore.readSession(s);
      expect(c.frames.length, 2);
      expect(c.skippedIndexLines, 2);
      expect(c.unindexedBytes, 3);
    });

    test('a missing session reads as empty', () async {
      final c = await RecordingStore.readSession(RecordingSession.forDir('${tmp.path}/sessions/none'));
      expect(c.frames, isEmpty);
    });

    test('latestSession picks the most recently written audio', () async {
      final a = await write('a', [frame(1, [1])]);
      final b = await write('b', [frame(1, [1])]);
      File(a.audioPath).setLastModifiedSync(DateTime(2026, 1, 2));
      File(b.audioPath).setLastModifiedSync(DateTime(2026, 1, 1));
      expect((await RecordingStore.latestSession(tmp))!.id, 'a');
      File(b.audioPath).setLastModifiedSync(DateTime(2026, 1, 3));
      expect((await RecordingStore.latestSession(tmp))!.id, 'b');
    });

    test('latestSession is null with no recordings', () async {
      expect(await RecordingStore.latestSession(tmp), isNull);
    });

    test('only one open session per store', () async {
      final store = RecordingStore(tmp);
      await store.startSession(id: 'x');
      expect(() => store.startSession(id: 'y'), throwsStateError);
      await store.close();
    });

    test('append without an open session fails loudly (as a future error)', () async {
      final store = RecordingStore(tmp);
      await expectLater(store.append(frame(1, [1])), throwsStateError);
    });

    test('rollover at midnight: frames before the call go to the old day, after it to the new', () async {
      final store = RecordingStore(tmp);
      final d1 = await store.startSession(id: '2026-12-05');
      // No awaits between the calls: order of calls alone decides the day.
      final writes = <Future<void>>[for (var i = 0; i < 50; i++) store.append(frame(i, [i]))];
      final roll = store.rollTo('2026-12-06');
      expect(store.session!.id, '2026-12-06', reason: 'the new day is current at once');
      writes.addAll([for (var i = 50; i < 100; i++) store.append(frame(i, [i, i]))]);
      final d2 = await roll;
      await Future.wait(writes);
      await store.close();

      final c1 = await RecordingStore.readSession(d1);
      final c2 = await RecordingStore.readSession(d2);
      expect([for (final f in c1.frames) f.timestampMs], List.generate(50, (i) => i));
      expect([for (final f in c2.frames) f.timestampMs], List.generate(50, (i) => 50 + i));
      expect(c2.frames.first.bytes, [50, 50], reason: 'offsets restart at 0 in the new file');
      expect((c1.skippedIndexLines, c1.unindexedBytes, c2.skippedIndexLines, c2.unindexedBytes), (0, 0, 0, 0));
      expect(File(d1.audioPath).lengthSync(), 50);
      expect(File(d2.audioPath).lengthSync(), 100);
    });

    test('rollover into a day that already has audio appends to it', () async {
      await write('d2', [frame(1, [1, 2])]);
      final store = RecordingStore(tmp);
      await store.startSession(id: 'd1');
      final d2 = await store.rollTo('d2');
      expect(store.bytesWritten, 2);
      await store.append(frame(2, [3]));
      await store.close();
      final c = await RecordingStore.readSession(d2);
      expect([for (final f in c.frames) f.bytes.toList()], [
        [1, 2],
        [3],
      ]);
    });

    test('rollover to the current day is a no-op', () async {
      final store = RecordingStore(tmp);
      final s = await store.startSession(id: 'd1');
      expect(await store.rollTo('d1'), same(s));
      await store.close();
    });

    test('a failed rollover keeps recording in the old day', () async {
      // A file where the new day's directory should go makes the open fail.
      File('${tmp.path}/sessions/bad').createSync(recursive: true);
      final store = RecordingStore(tmp);
      final d1 = await store.startSession(id: 'd1');
      final roll = store.rollTo('bad');
      final late = store.append(frame(1, [1])); // queued behind the failing roll
      await expectLater(roll, throwsA(isA<FileSystemException>()));
      await late;
      expect(store.session!.id, 'd1');
      await store.append(frame(2, [2]));
      await store.close();
      expect([for (final f in (await RecordingStore.readSession(d1)).frames) f.timestampMs], [1, 2]);
    });

    test('close still writes frames appended just before it', () async {
      final store = RecordingStore(tmp);
      final s = await store.startSession(id: 'x');
      final writes = [for (var i = 0; i < 20; i++) store.append(frame(i, [i]))];
      final closed = store.close();
      await expectLater(store.append(frame(99, [9])), throwsStateError);
      await Future.wait(writes);
      await closed;
      expect((await RecordingStore.readSession(s)).frames.length, 20);
    });

    test('many concurrent appends keep offsets consistent', () async {
      final store = RecordingStore(tmp);
      final s = await store.startSession(id: 'burst');
      await Future.wait([
        for (var i = 0; i < 200; i++) store.append(frame(i, List.filled(1 + i % 7, i % 256))),
      ]);
      await store.close();
      final c = await RecordingStore.readSession(s);
      expect(c.frames.length, 200);
      for (var i = 0; i < 200; i++) {
        expect(c.frames[i].bytes, List.filled(1 + i % 7, i % 256));
      }
    });
  });

  group('SerialQueue', () {
    test('runs operations one at a time, in order', () async {
      final q = SerialQueue();
      final log = <String>[];
      Future<void> op(String name, int ms) async {
        log.add('start $name');
        await Future<void>.delayed(Duration(milliseconds: ms));
        log.add('end $name');
      }

      await Future.wait([q.run(() => op('a', 20)), q.run(() => op('b', 1)), q.run(() => op('c', 5))]);
      expect(log, ['start a', 'end a', 'start b', 'end b', 'start c', 'end c']);
    });

    test('a failure reaches its caller and does not block later operations', () async {
      final q = SerialQueue();
      final failed = q.run<void>(() async => throw const FileSystemException('disk full'));
      final next = q.run(() async => 42);
      await expectLater(failed, throwsA(isA<FileSystemException>()));
      expect(await next, 42);
      await q.drain();
    });
  });
}
