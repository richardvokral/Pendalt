import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_services.dart';
import 'ble/ble_logging.dart';
import 'build_info.dart';
import 'recording/foreground_service.dart';
import 'sync/log_outbox.dart';
import 'ui/home_shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Log to a file on the phone (shareable from the debug screen; no adb).
  try {
    final docs = await getApplicationDocumentsDirectory();
    CaptureLog.instance.attachFile(Directory(p.join(docs.path, 'logs')));
  } catch (e, st) {
    Logger.error('main: could not open the log file, logging to logcat only: $e\n$st');
  }

  // Info, warning and error lines also go to the server (web admin → Logs)
  // with every sync.
  LogOutbox? logs;
  try {
    logs = await LogOutbox.load(await getApplicationDocumentsDirectory());
    logs.attach();
  } catch (e, st) {
    Logger.error('main: could not start the server log outbox: $e\n$st');
  }

  // Nothing fails silently: framework and uncaught async errors go to the log.
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    Logger.error('Flutter error: ${details.exceptionAsString()}\n${details.stack}');
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    Logger.error('Uncaught error: $error\n$stack');
    return true;
  };

  Logger.info('App start: build $pendaltBuild, '
      '${kReleaseMode ? 'release' : kProfileMode ? 'profile' : 'debug'} mode, '
      '${Platform.operatingSystem} ${Platform.operatingSystemVersion}');

  ForegroundServiceController.init();
  final services = await AppServices.create(logs: logs);
  runApp(PendantLifelogApp(services: services));
}

class PendantLifelogApp extends StatelessWidget {
  final AppServices services;
  const PendantLifelogApp({super.key, required this.services});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pendant Lifelog',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: HomeShell(services: services),
    );
  }
}
