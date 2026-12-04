import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'ble/ble_logging.dart';
import 'build_info.dart';
import 'recording/foreground_service.dart';
import 'ui/debug_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Log to a file on the phone (shareable from the debug screen; no adb).
  try {
    final docs = await getApplicationDocumentsDirectory();
    CaptureLog.instance.attachFile(Directory(p.join(docs.path, 'logs')));
  } catch (e, st) {
    Logger.error('main: could not open the log file, logging to logcat only: $e\n$st');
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
  runApp(const PendantLifelogApp());
}

class PendantLifelogApp extends StatelessWidget {
  const PendantLifelogApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pendant Lifelog',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: const DebugScreen(),
    );
  }
}
