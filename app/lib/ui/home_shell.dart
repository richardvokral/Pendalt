import 'package:flutter/material.dart';

import '../app_services.dart';
import '../ble/ble_logging.dart';
import 'days_screen.dart';
import 'debug_screen.dart';
import 'settings_screen.dart';

/// Days | Pendant | Settings. Every tab stays alive (IndexedStack), and the
/// recording and the sync run underneath, whichever tab is open.
class HomeShell extends StatefulWidget {
  final AppServices services;
  const HomeShell({super.key, required this.services});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    // Permission prompts need the activity: start once the first frame is up.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.services.start().catchError((Object e, StackTrace st) {
        Logger.error('HomeShell: starting the pendant link and sync failed: $e\n$st');
      });
      // A pendant not set up yet: open its tab.
      if (widget.services.settings.pendantId == null && mounted) setState(() => _tab = 1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.services;
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          DaysScreen(sync: s.sync),
          DebugScreen(controller: s.controller, pendant: s.pendant),
          SettingsScreen(sync: s.sync),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.calendar_month), label: 'Days'),
          NavigationDestination(icon: Icon(Icons.sensors), label: 'Pendant'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'Settings'),
        ],
      ),
    );
  }
}
