import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import '../ble/ble_constants.dart';
import '../ble/ble_types.dart';
import '../recording/conversation_segmenter.dart';
import '../recording/foreground_service.dart';
import '../recording/frame_stitcher.dart';
import '../recording/recording_controller.dart';
import '../recording/recording_store.dart';

/// M0/M1 test harness (NOT the product UI): scan, connect, watch the
/// bytes/frames counters climb, pull backlog, and verify the stored audio
/// stitches into one continuous timeline.
class DebugScreen extends StatefulWidget {
  const DebugScreen({super.key});

  @override
  State<DebugScreen> createState() => _DebugScreenState();
}

class _DebugScreenState extends State<DebugScreen> {
  final RecordingController _controller = RecordingController();
  final List<ScanResult> _results = [];
  StreamSubscription<List<ScanResult>>? _scanSub;
  bool _scanning = false;

  @override
  void dispose() {
    _scanSub?.cancel();
    FlutterBluePlus.stopScan();
    _controller.disconnect();
    super.dispose();
  }

  Future<void> _ensurePermissions() async {
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.notification,
      Permission.locationWhenInUse, // needed to scan on Android < 12
    ].request();
  }

  Future<void> _scan() async {
    await _ensurePermissions();
    setState(() {
      _results.clear();
      _scanning = true;
    });
    _scanSub?.cancel();
    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      setState(() {
        _results
          ..clear()
          ..addAll(results);
      });
    });
    try {
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
      await FlutterBluePlus.isScanning.where((s) => s == false).first;
    } catch (e) {
      _snack('Scan failed: $e');
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _connect(BluetoothDevice device) async {
    await FlutterBluePlus.stopScan();
    try {
      await ForegroundServiceController.start();
      await _controller.connect(device.remoteId.str);
      _snack('Connected & capturing');
    } catch (e) {
      _snack('Connect failed: $e');
    }
  }

  Future<void> _disconnect() async {
    await _controller.disconnect();
    await ForegroundServiceController.stop();
  }

  Future<void> _verifyStoredAudio() async {
    final session = _controller.session;
    if (session == null) {
      _snack('No session yet');
      return;
    }
    final frames = await RecordingStore.loadFrames(session);
    final timeline = FrameStitcher.stitch(frames);
    final segments =
        const ConversationSegmenter(silenceGap: Duration(seconds: 30)).segment(timeline);
    final spanMs = timeline.isEmpty
        ? 0
        : timeline.last.timestampMs - timeline.first.timestampMs;
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Stored audio (stitch round-trip)'),
        content: Text(
          'stored frames: ${frames.length}\n'
          'unique (stitched): ${timeline.length}\n'
          'conversations: ${segments.length}\n'
          'timeline span: ${(spanMs / 1000).toStringAsFixed(1)} s\n\n'
          'Decode-to-WAV playback is added at the M1 Opus step; this confirms '
          'the lossless round-trip + continuity.',
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
      ),
    );
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pendant Lifelog — capture debug')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _statusCard(),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _scanning ? null : _scan,
                    icon: const Icon(Icons.bluetooth_searching),
                    label: Text(_scanning ? 'Scanning…' : 'Scan'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _disconnect,
                    icon: const Icon(Icons.link_off),
                    label: const Text('Disconnect'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _controller.startBacklogSync,
                    icon: const Icon(Icons.download),
                    label: const Text('Pull backlog'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _controller.stopBacklogSync,
                    icon: const Icon(Icons.stream),
                    label: const Text('Live mode'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _verifyStoredAudio,
              icon: const Icon(Icons.fact_check),
              label: const Text('Verify stored audio'),
            ),
            const Divider(height: 28),
            Text('Nearby devices', style: Theme.of(context).textTheme.titleMedium),
            Expanded(child: _deviceList()),
          ],
        ),
      ),
    );
  }

  Widget _statusCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ValueListenableBuilder<DeviceConnectionState>(
              valueListenable: _controller.connectionState,
              builder: (_, state, _) => _kv('Connection', state.name),
            ),
            ValueListenableBuilder<String>(
              valueListenable: _controller.status,
              builder: (_, s, _) => _kv('Status', s),
            ),
            ValueListenableBuilder<int>(
              valueListenable: _controller.bytesReceived,
              builder: (_, b, _) => _kv('Bytes received', '$b'),
            ),
            ValueListenableBuilder<int>(
              valueListenable: _controller.framesReceived,
              builder: (_, f, _) => _kv('Frames received', '$f'),
            ),
            ValueListenableBuilder<int>(
              valueListenable: _controller.batteryLevel,
              builder: (_, lvl, _) => _kv('Battery', lvl < 0 ? '—' : '$lvl%'),
            ),
            ValueListenableBuilder<bool>(
              valueListenable: _controller.backlogSyncing,
              builder: (_, on, _) => _kv('Backlog sync', on ? 'ON' : 'off'),
            ),
            ValueListenableBuilder<String?>(
              valueListenable: _controller.sessionDir,
              builder: (_, dir, _) => _kv('Session', dir ?? '—'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(width: 130, child: Text(k, style: const TextStyle(color: Colors.grey))),
            Expanded(child: Text(v, overflow: TextOverflow.ellipsis)),
          ],
        ),
      );

  Widget _deviceList() {
    final visible = _results.where((r) => r.device.platformName.isNotEmpty).toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
    if (visible.isEmpty) {
      return const Center(child: Text('No named devices yet — tap Scan'));
    }
    return ListView.builder(
      itemCount: visible.length,
      itemBuilder: (_, i) {
        final r = visible[i];
        final isPendant = r.advertisementData.serviceUuids
            .any((g) => g.str128.toLowerCase() == limitlessServiceUuid.toLowerCase());
        return ListTile(
          leading: Icon(isPendant ? Icons.sensors : Icons.bluetooth,
              color: isPendant ? Colors.teal : null),
          title: Text(r.device.platformName),
          subtitle: Text('${r.device.remoteId.str}   rssi ${r.rssi}'
              '${isPendant ? '   • Limitless' : ''}'),
          trailing: FilledButton(onPressed: () => _connect(r.device), child: const Text('Connect')),
        );
      },
    );
  }
}
