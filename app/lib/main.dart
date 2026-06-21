import 'package:flutter/material.dart';

import 'recording/foreground_service.dart';
import 'ui/debug_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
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
