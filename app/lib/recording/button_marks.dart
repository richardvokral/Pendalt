import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../ble/button_events.dart';
import 'recording_store.dart';

/// One press of the pendant's button, at the phone's time of arrival.
class ButtonMark {
  final int atMs;
  final PendantButtonEvent event;
  const ButtonMark(this.atMs, this.event);

  Map<String, Object?> toJson() => {'at': atMs, 'event': event.code};

  static ButtonMark? fromJson(Map<String, dynamic> j) {
    final at = j['at'];
    final event = PendantButtonEvent.ofCode((j['event'] as num?)?.toInt() ?? -1);
    if (at is! num || event == null) return null;
    return ButtonMark(at.toInt(), event);
  }

  @override
  bool operator ==(Object other) => other is ButtonMark && other.atMs == atMs && other.event == event;

  @override
  int get hashCode => Object.hash(atMs, event);

  @override
  String toString() => '${event.label} at ${DateTime.fromMillisecondsSinceEpoch(atMs)}';
}

/// The pendant's button presses, kept as marks on the timeline: one JSON line
/// per press in `marks/<day>.jsonl` (the local day of the press), appended and
/// never rewritten. A short press is how the Limitless app starred a moment;
/// the marks wait here until they go to the server with the audio.
///
/// Presses arrive over Bluetooth, so only presses while the pendant is
/// connected are seen (whether the pendant stores presses made while away is
/// not known yet).
class ButtonMarks {
  final Directory dir;

  ButtonMarks(Directory baseDir) : dir = Directory(p.join(baseDir.path, 'marks'));

  Future<void> _writing = Future.value();

  File _file(String day) => File(p.join(dir.path, '$day.jsonl'));

  /// Appends [mark] to its day's file. Writes run one at a time, in order.
  Future<void> add(ButtonMark mark) {
    final done = _writing.then((_) async {
      await dir.create(recursive: true);
      final day = RecordingStore.dayId(DateTime.fromMillisecondsSinceEpoch(mark.atMs));
      await _file(day).writeAsString('${jsonEncode(mark.toJson())}\n', mode: FileMode.append, flush: true);
    });
    _writing = done.catchError((Object _) {}); // the caller gets (and logs) the error
    return done;
  }

  /// The marks of [day] (`2026-12-06`), oldest first. Unreadable lines are
  /// skipped.
  Future<List<ButtonMark>> forDay(String day) async {
    await _writing;
    final f = _file(day);
    if (!await f.exists()) return const [];
    final marks = <ButtonMark>[];
    for (final line in await f.readAsLines()) {
      if (line.trim().isEmpty) continue;
      final Object? j;
      try {
        j = jsonDecode(line);
      } on FormatException {
        continue;
      }
      final m = j is Map<String, dynamic> ? ButtonMark.fromJson(j) : null;
      if (m != null) marks.add(m);
    }
    return marks;
  }
}
