import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';

import '../ble/ble_constants.dart';
import '../ble/ble_logging.dart';
import '../ble/ble_types.dart';
import '../build_info.dart';
import '../recording/backlog_offloader.dart';
import '../recording/pendant_link.dart';
import '../recording/recording_controller.dart';
import '../recording/recording_store.dart';
import '../recording/session_exporter.dart';
import 'format.dart';
import 'pendant_guide_screen.dart';

/// Export work runs off the UI isolate; a top-level function so the closure
/// captures only these (sendable) arguments.
Future<ExportReport> _exportInBackground(RecordingSession session, String outputPath, Duration? last) =>
    Isolate.run(() => SessionExporter.export(session, outputPath: outputPath, last: last));

const TextStyle _mono = TextStyle(fontFamily: 'monospace', fontSize: 12);

/// The Pendant tab, still the M0/M1 test harness: pick the pendant (scan →
/// connect remembers it), watch the bytes/frames counters climb, pull
/// backlog, then export the stored session as a playable .ogg with a
/// continuity report — and share recordings and logs straight from the
/// phone (no adb). Recording keeps running when the tab is left: the
/// controller belongs to the app, not to this screen.
class DebugScreen extends StatefulWidget {
  final RecordingController controller;
  final PendantLink pendant;
  const DebugScreen({super.key, required this.controller, required this.pendant});

  @override
  State<DebugScreen> createState() => _DebugScreenState();
}

class _DebugScreenState extends State<DebugScreen> {
  RecordingController get _controller => widget.controller;
  PendantLink get _pendant => widget.pendant;
  final List<ScanResult> _results = [];
  StreamSubscription<List<ScanResult>>? _scanSub;
  bool _scanning = false;
  bool _exporting = false;

  @override
  void dispose() {
    _scanSub?.cancel();
    FlutterBluePlus.stopScan();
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
      final name = device.platformName.isEmpty ? device.remoteId.str : device.platformName;
      await _pendant.connectTo(device.remoteId.str, name);
      _snack('Connected & capturing. This pendant is remembered.');
    } catch (e) {
      _snack('Connect failed: $e');
    }
  }

  Future<void> _reconnect() async {
    await _ensurePermissions();
    await _pendant.reconnect();
  }

  Future<void> _disconnect() => _pendant.disconnect();

  Future<void> _forget() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Forget this pendant?'),
        content: Text('${_pendant.pendantName ?? 'The pendant'} is disconnected and no longer connected '
            'automatically. Recordings stay on the phone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Forget')),
        ],
      ),
    );
    if (ok == true) await _pendant.forget();
  }

  Future<void> _setAutoOffload(bool on) async {
    if (on) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Auto-offload the pendant?'),
          content: const Text(
            'After every connect and reconnect the app downloads what the pendant stored '
            'and tells the pendant to free those pages once they are saved on this phone.\n\n'
            'Freed audio then exists only on this phone. Uninstalling the app deletes it, and '
            'until the signing secrets are set every new build has to be installed fresh. '
            'Export & share anything you want to keep before installing a new build.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn on')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _controller.setAutoOffload(on);
  }

  // ---- M1 playback test: export → report → play / share ----

  Future<void> _exportAndCheck() async {
    final docs = await getApplicationDocumentsDirectory();
    final session = _controller.session ?? await RecordingStore.latestSession(docs);
    if (session == null) {
      _snack('Nothing recorded yet');
      return;
    }
    if (!mounted) return;
    final choice = await showDialog<(String, Duration?)>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('Export ${session.id}'),
        children: [
          for (final c in const <(String, String, Duration?)>[
            ('Last 10 minutes', 'last10m', Duration(minutes: 10)),
            ('Last hour', 'last60m', Duration(hours: 1)),
            ('Whole session (slow for a long day)', 'full', null),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, (c.$2, c.$3)),
              child: Text(c.$1),
            ),
        ],
      ),
    );
    if (choice == null) return;

    final out = p.join(docs.path, 'exports', '${session.id}-${choice.$1}.ogg');
    setState(() => _exporting = true);
    try {
      final report = await _exportInBackground(session, out, choice.$2);
      Logger.info('Export & check:\n${report.summary()}');
      if (mounted) _showReport(report);
    } catch (e, st) {
      Logger.error('Export of ${session.id} failed: $e\n$st');
      _snack('Export failed: $e');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  void _showReport(ExportReport report) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(report.isIntact ? 'Export: intact' : 'Export: check report'),
        content: SingleChildScrollView(child: SelectableText(report.summary(), style: _mono)),
        actions: [
          TextButton(
            onPressed: () => _share([report.outputPath], 'audio/ogg', report.summary()),
            child: const Text('Share'),
          ),
          TextButton(
            onPressed: report.stats.frames == 0
                ? null
                : () {
                    Navigator.pop(ctx);
                    _play(report.outputPath);
                  },
            child: const Text('Play'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  void _play(String path) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => _PlayerSheet(path: path),
    );
  }

  Future<void> _share(List<String> paths, String mimeType, [String? text]) async {
    try {
      await SharePlus.instance.share(ShareParams(
        files: [for (final path in paths) XFile(path, mimeType: mimeType)],
        text: text,
      ));
    } catch (e, st) {
      Logger.error('Share of $paths failed: $e\n$st');
      _snack('Share failed: $e');
    }
  }

  // ---- Logs and pendant storage (app-bar menu) ----

  void _showRecentLog() {
    final lines = CaptureLog.instance.recentLines();
    final shown = lines.length > 300 ? lines.sublist(lines.length - 300) : lines;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Recent log (${shown.length} lines)'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            reverse: true, // open at the newest line
            child: SelectableText(shown.join('\n'), style: _mono),
          ),
        ),
        actions: [
          TextButton(onPressed: _shareLogs, child: const Text('Share log')),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<void> _shareLogs() async {
    // Today's and yesterday's files: enough to cover an overnight test.
    final files = CaptureLog.instance.logFiles().take(2).map((f) => f.path).toList();
    if (files.isEmpty) {
      _snack('No log file (see Recent log)');
      return;
    }
    await _share(files, 'text/plain', 'Pendant Lifelog log, build $pendaltBuild');
  }

  Future<void> _showPendantStorage() async {
    final status = await _controller.pendantStorageStatus();
    if (!mounted) return;
    if (status == null) {
      _snack('No answer: connect to the pendant first');
      return;
    }
    final total = status['total_capture_pages'];
    final free = status['free_capture_pages'];
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Pendant storage'),
        content: SelectableText(
          [
            for (final e in status.entries) '${e.key}: ${e.value}',
            if (total != null && free != null) 'used pages: ${total - free}',
          ].join('\n'),
          style: _mono,
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }

  /// The pendant holds pages it never sends: nothing after them can be freed
  /// until the person agrees to free them too.
  Widget _resumeGapCard(ResumeGap gap) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Pages ${gap.from}–${gap.to} are stuck: the pendant never sends them (${gap.missing} not on the phone), '
              'so no page after them can be freed and every download starts again at ${gap.resumedAt}.',
              style: TextStyle(color: scheme.onErrorContainer),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(onPressed: () => _confirmFreeGap(gap), child: const Text('Free these pages…')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmFreeGap(ResumeGap gap) async {
    if (!_controller.autoOffload.value) {
      _snack('Turn on Auto-offload first: it is what frees pages on the pendant');
      return;
    }
    final at = gap.resumedAtMs;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Free ${gap.missing} pages the phone doesn\'t have?'),
        content: Text(
          'Pages ${gap.from}–${gap.to} are on the pendant but not on the phone, and the pendant never sends them: '
          'every download starts at page ${gap.resumedAt}'
          '${at == null ? '' : ', recorded ${dateTimeLabel(at)}'}. Their audio is older than that.\n\n'
          'Freeing deletes them from the pendant for good; that audio is lost. Then the pendant can also free '
          'everything the phone already has, and downloads become short again.\n\n'
          'Nothing else changes: pages the phone doesn\'t have are never freed without asking.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Free them')),
        ],
      ),
    );
    if (ok != true) return;
    unawaited(_controller.freeResumeGap(gap));
    _snack('Freeing: see Backlog above; the card goes once the pendant has freed them');
  }

  void _openGuide() =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const PendantGuideScreen()));

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pendant'),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(18),
          child: Text('build $pendaltBuild', style: Theme.of(context).textTheme.labelSmall),
        ),
        actions: [
          IconButton(
            tooltip: 'Pendant guide (LED, button, restart)',
            icon: const Icon(Icons.help_outline),
            onPressed: _openGuide,
          ),
          PopupMenuButton<VoidCallback>(
            onSelected: (action) => action(),
            itemBuilder: (_) => [
              PopupMenuItem(value: _showRecentLog, child: const Text('Recent log')),
              PopupMenuItem(value: _shareLogs, child: const Text('Share log')),
              PopupMenuItem(value: _showPendantStorage, child: const Text('Pendant storage')),
              PopupMenuItem(value: _forget, child: const Text('Forget pendant')),
            ],
          ),
        ],
      ),
      // Scrolls as a whole: the status card, the stuck-pages card and the
      // scan results don't fit every screen.
      body: ListView(
        padding: const EdgeInsets.all(16),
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
                child: ValueListenableBuilder<PendantLinkState>(
                  valueListenable: _pendant.state,
                  builder: (_, state, _) => switch (state) {
                    PendantLinkState.none => const OutlinedButton(onPressed: null, child: Text('No pendant yet')),
                    PendantLinkState.off || PendantLinkState.noPermission => OutlinedButton.icon(
                        onPressed: _reconnect,
                        icon: const Icon(Icons.link),
                        label: const Text('Connect'),
                      ),
                    _ => OutlinedButton.icon(
                        onPressed: _disconnect,
                        icon: const Icon(Icons.link_off),
                        label: const Text('Disconnect'),
                      ),
                  },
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
          ValueListenableBuilder<bool>(
            valueListenable: _controller.autoOffload,
            builder: (_, on, _) => SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('Auto-offload pendant'),
              subtitle: const Text('Pull backlog on every (re)connect; free pages once saved'),
              value: on,
              onChanged: _setAutoOffload,
            ),
          ),
          ValueListenableBuilder<ResumeGap?>(
            valueListenable: _controller.resumeGap,
            builder: (_, gap, _) => gap == null ? const SizedBox.shrink() : _resumeGapCard(gap),
          ),
          OutlinedButton.icon(
            onPressed: _exporting ? null : _exportAndCheck,
            icon: const Icon(Icons.fact_check),
            label: Text(_exporting ? 'Exporting…' : 'Export & check'),
          ),
          if (_exporting) const LinearProgressIndicator(),
          const Divider(height: 28),
          Text('Nearby devices', style: Theme.of(context).textTheme.titleMedium),
          ..._deviceTiles(),
        ],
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
            ValueListenableBuilder<PendantLinkState>(
              valueListenable: _pendant.state,
              builder: (_, state, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _kv('Pendant', _pendant.pendantId == null ? 'none — Scan, then Connect' : '${_pendant.pendantName} (${_pendant.pendantId})'),
                  ValueListenableBuilder<DateTime?>(
                    valueListenable: _pendant.nextAttempt,
                    builder: (_, next, _) => _kv('Link', _linkText(state, next)),
                  ),
                ],
              ),
            ),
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
            ValueListenableBuilder<String?>(
              valueListenable: _controller.backlog,
              builder: (_, progress, _) => _kv('Backlog', progress ?? 'idle'),
            ),
            ListenableBuilder(
              listenable: Listenable.merge([_controller.lastButton, _controller.buttonPressesToday]),
              builder: (_, _) {
                final last = _controller.lastButton.value;
                final today = _controller.buttonPressesToday.value;
                return _kv('Button', last == null
                    ? 'no press seen yet'
                    : '${last.event.label} at ${clock(last.atMs)} · $today today');
              },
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

  static String _linkText(PendantLinkState state, DateTime? next) => switch (state) {
        PendantLinkState.none => '—',
        PendantLinkState.connecting => 'connecting…',
        PendantLinkState.connected => 'connected (reconnects by itself)',
        PendantLinkState.waiting => next == null
            ? 'not reachable; trying again'
            : 'not reachable; trying again at ${next.hour.toString().padLeft(2, '0')}:'
                '${next.minute.toString().padLeft(2, '0')}:${next.second.toString().padLeft(2, '0')}',
        PendantLinkState.off => 'disconnected by you',
        PendantLinkState.noPermission => 'Bluetooth permission missing',
      };

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(width: 130, child: Text(k, style: const TextStyle(color: Colors.grey))),
            Expanded(child: Text(v, overflow: TextOverflow.ellipsis)),
          ],
        ),
      );

  List<Widget> _deviceTiles() {
    final visible = _results.where((r) => r.device.platformName.isNotEmpty).toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
    if (visible.isEmpty) {
      return const [
        Padding(padding: EdgeInsets.symmetric(vertical: 24), child: Center(child: Text('No named devices yet — tap Scan'))),
      ];
    }
    return [
      for (final r in visible)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(_isPendant(r) ? Icons.sensors : Icons.bluetooth, color: _isPendant(r) ? Colors.teal : null),
          title: Text(r.device.platformName),
          subtitle: Text('${r.device.remoteId.str}   rssi ${r.rssi}'
              '${_isPendant(r) ? '   • Limitless' : ''}'),
          trailing: FilledButton(onPressed: () => _connect(r.device), child: const Text('Connect')),
        ),
    ];
  }

  static bool _isPendant(ScanResult r) =>
      r.advertisementData.serviceUuids.any((g) => g.str128.toLowerCase() == limitlessServiceUuid.toLowerCase());
}

/// Plays an exported .ogg (Android decodes Ogg Opus natively) with a seek
/// bar, to listen across reconnect points for clicks, jumps or repeats.
class _PlayerSheet extends StatefulWidget {
  final String path;
  const _PlayerSheet({required this.path});

  @override
  State<_PlayerSheet> createState() => _PlayerSheetState();
}

class _PlayerSheetState extends State<_PlayerSheet> {
  final AudioPlayer _player = AudioPlayer();
  String? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      await _player.setFilePath(widget.path);
      unawaited(_player.play().catchError((Object e, StackTrace st) {
        Logger.error('Playback of ${widget.path} failed: $e\n$st');
        if (mounted) setState(() => _error = '$e');
      }));
    } catch (e, st) {
      Logger.error('Cannot open ${widget.path} for playback: $e\n$st');
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  static String _fmt(Duration d) {
    String two(int v) => v.toString().padLeft(2, '0');
    final h = d.inHours;
    return '${h > 0 ? '$h:' : ''}${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(File(widget.path).uri.pathSegments.last, style: Theme.of(context).textTheme.titleSmall),
          if (_error != null)
            Text('Playback error: $_error', style: const TextStyle(color: Colors.red))
          else
            StreamBuilder<Duration?>(
              stream: _player.durationStream,
              builder: (_, durSnap) {
                final total = durSnap.data ?? Duration.zero;
                return StreamBuilder<Duration>(
                  stream: _player.positionStream,
                  builder: (_, posSnap) {
                    final pos = posSnap.data ?? Duration.zero;
                    final max = total.inMilliseconds.toDouble();
                    return Column(
                      children: [
                        Slider(
                          max: max > 0 ? max : 1,
                          value: pos.inMilliseconds.clamp(0, max > 0 ? max : 1).toDouble(),
                          onChanged: max > 0 ? (v) => _player.seek(Duration(milliseconds: v.round())) : null,
                        ),
                        Row(
                          children: [
                            Text('${_fmt(pos)} / ${_fmt(total)}', style: _mono),
                            const Spacer(),
                            StreamBuilder<PlayerState>(
                              stream: _player.playerStateStream,
                              builder: (_, st) {
                                final playing = st.data?.playing ?? false;
                                return IconButton.filled(
                                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                                  onPressed: () => playing ? _player.pause() : _player.play(),
                                );
                              },
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                );
              },
            ),
        ],
      ),
    );
  }
}
