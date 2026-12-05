import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../ble/ble_logging.dart';

/// The few capture switches the user sets on the debug screen, kept in
/// `settings.json` in the app's documents directory.
class CaptureSettings {
  final File file;

  /// Pull the pendant's backlog automatically after every (re)connect and
  /// free the pages on the pendant once they are saved on the phone.
  /// Off by default: freed pages exist only on the phone afterwards.
  bool autoOffload;

  CaptureSettings._(this.file, {this.autoOffload = false});

  static Future<CaptureSettings> load(Directory dir) async {
    final file = File(p.join(dir.path, 'settings.json'));
    try {
      if (!await file.exists()) return CaptureSettings._(file);
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, dynamic>) throw const FormatException('not a JSON object');
      return CaptureSettings._(file, autoOffload: json['autoOffload'] == true);
    } catch (e) {
      Logger.warning('CaptureSettings: cannot read ${file.path} ($e); using defaults');
      return CaptureSettings._(file);
    }
  }

  /// Written to a temporary file first, so a crash can't leave half a file.
  Future<void> save() async {
    final tmp = File('${file.path}.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(jsonEncode({'autoOffload': autoOffload}), flush: true);
    await tmp.rename(file.path);
  }
}
