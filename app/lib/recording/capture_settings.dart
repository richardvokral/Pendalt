import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../api/pendalt_api.dart';
import '../ble/ble_logging.dart';

/// The app's few settings, kept in `settings.json` in the app's documents
/// directory.
class CaptureSettings {
  final File file;

  /// Pull the pendant's backlog automatically after every (re)connect and
  /// free the pages on the pendant once they are saved on the phone.
  /// Off by default: freed pages exist only on the phone afterwards.
  bool autoOffload;

  /// The one pendant this phone records from: connected automatically when
  /// the app starts. Null until a pendant has connected once.
  String? pendantId;
  String? pendantName;

  /// The web backend and this phone's token, from the connection code.
  ServerLink? server;

  CaptureSettings._(this.file, {this.autoOffload = false, this.pendantId, this.pendantName, this.server});

  static Future<CaptureSettings> load(Directory dir) async {
    final file = File(p.join(dir.path, 'settings.json'));
    try {
      if (!await file.exists()) return CaptureSettings._(file);
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, dynamic>) throw const FormatException('not a JSON object');
      final pendant = json['pendant'];
      return CaptureSettings._(
        file,
        autoOffload: json['autoOffload'] == true,
        pendantId: pendant is Map && pendant['id'] is String ? pendant['id'] as String : null,
        pendantName: pendant is Map && pendant['name'] is String ? pendant['name'] as String : null,
        server: ServerLink.fromJson(json['server']),
      );
    } catch (e) {
      Logger.warning('CaptureSettings: cannot read ${file.path} ($e); using defaults');
      return CaptureSettings._(file);
    }
  }

  /// Written to a temporary file first, so a crash can't leave half a file.
  Future<void> save() async {
    final tmp = File('${file.path}.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(
      jsonEncode({
        'autoOffload': autoOffload,
        if (pendantId != null) 'pendant': {'id': pendantId, 'name': pendantName},
        if (server != null) 'server': server!.toJson(),
      }),
      flush: true,
    );
    await tmp.rename(file.path);
  }
}
