import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Keeps BLE capture alive with the screen off (M1) via an Android foreground
/// service of type `connectedDevice` (correct for "receiving data from a
/// connected BLE device"). BLE + recording run in the app's main isolate; this
/// service just holds the process alive with a persistent notification.
class ForegroundServiceController {
  static const String _channelId = 'pendant_capture';

  /// Call once during app start (before runApp ideally).
  static void init() {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: _channelId,
        channelName: 'Pendant capture',
        channelDescription: 'Keeps the pendant audio capture running.',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: false,
      ),
    );
  }

  /// Request the runtime bits a long-running capture needs, then start.
  static Future<void> start() async {
    await FlutterForegroundTask.requestNotificationPermission();
    if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
      await FlutterForegroundTask.requestIgnoreBatteryOptimization();
    }
    if (await FlutterForegroundTask.isRunningService) return;
    await FlutterForegroundTask.startService(
      serviceTypes: [ForegroundServiceTypes.connectedDevice],
      notificationTitle: 'Pendant Lifelog',
      notificationText: 'Capturing audio…',
    );
  }

  static Future<void> stop() async {
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.stopService();
    }
  }
}
