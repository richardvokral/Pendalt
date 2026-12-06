import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'recording/capture_settings.dart';
import 'recording/pendant_link.dart';
import 'recording/recording_controller.dart';
import 'sync/log_outbox.dart';
import 'sync/sync_service.dart';

/// What the whole app shares: one recording controller (it keeps recording
/// whichever tab is open), the remembered pendant and the server sync.
class AppServices {
  final Directory docs;
  final CaptureSettings settings;
  final RecordingController controller;
  final PendantLink pendant;
  final SyncService sync;

  AppServices._(this.docs, this.settings, this.controller, this.pendant, this.sync);

  /// [logs]: the app's log lines on their way to the server (see main).
  static Future<AppServices> create({LogOutbox? logs}) async {
    final docs = await getApplicationDocumentsDirectory();
    final settings = await CaptureSettings.load(docs);
    final controller = RecordingController();
    await controller.init(settings: settings, docs: docs);
    return AppServices._(
      docs,
      settings,
      controller,
      PendantLink(controller, settings),
      SyncService(
        baseDir: docs,
        settings: settings,
        // A backlog download is running: its audio lands in the hours the
        // uploader would cut, so uploads wait for it.
        offloadRunning: () => controller.backlog.value != null,
        logs: logs,
      ),
    );
  }

  /// Connect the remembered pendant and start syncing. Call once the first
  /// frame is up (permission prompts need the activity).
  Future<void> start() async {
    await sync.start();
    await pendant.start();
  }
}
