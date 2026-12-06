import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/pendalt_api.dart';
import '../build_info.dart';
import '../sync/sync_service.dart';
import 'format.dart';

/// The server link (connection code from the web admin) and the sync state.
class SettingsScreen extends StatefulWidget {
  final SyncService sync;
  const SettingsScreen({super.key, required this.sync});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _testing = false;

  SyncService get _sync => widget.sync;

  void _snack(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _enterCode() async {
    final clip = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    if (!mounted) return;
    final code = await showDialog<String>(
      context: context,
      builder: (_) => _ConnectionCodeDialog(initial: ServerLink.parse(clip) != null ? clip.trim() : ''),
    );
    if (code == null) return;
    final link = ServerLink.parse(code);
    if (link == null) {
      _snack('That is not a connection code (expected https://…#pdt_…)');
      return;
    }
    setState(() => _testing = true);
    try {
      final api = PendaltApi(link);
      try {
        final device = await api.ping();
        await _sync.setServer(link);
        _snack('Connected as "$device". Uploading starts now.');
      } finally {
        api.close();
      }
    } catch (e) {
      _snack('The server did not accept it: $e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _test() async {
    final link = _sync.server;
    if (link == null) return;
    setState(() => _testing = true);
    final api = PendaltApi(link);
    try {
      _snack('OK: this phone is "${await api.ping()}" on ${link.base.host}');
    } catch (e) {
      _snack('Failed: $e');
    } finally {
      api.close();
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Disconnect from the server?'),
        content: const Text('Nothing is uploaded until a connection code is added again. '
            'Recordings stay on the phone; what was uploaded stays on the server.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (ok == true) {
      await _sync.setServer(null);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final link = _sync.server;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Server', style: text.titleMedium),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(link == null ? 'Not connected. Recordings stay on the phone.' : link.label),
                  if (_sync.serverTimezone != null && _sync.serverTimezone!.isNotEmpty)
                    Text('Days on the server are in ${_sync.serverTimezone}.', style: text.bodySmall),
                  const SizedBox(height: 12),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    FilledButton.icon(
                      onPressed: _testing ? null : _enterCode,
                      icon: const Icon(Icons.qr_code),
                      label: Text(link == null ? 'Add connection code' : 'Change'),
                    ),
                    if (link != null)
                      OutlinedButton(onPressed: _testing ? null : _test, child: const Text('Test')),
                    if (link != null)
                      OutlinedButton(onPressed: _testing ? null : _remove, child: const Text('Disconnect')),
                  ]),
                  if (_testing) const Padding(padding: EdgeInsets.only(top: 8), child: LinearProgressIndicator()),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text('Sync', style: text.titleMedium),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: ValueListenableBuilder<SyncStatus>(
                valueListenable: _sync.status,
                builder: (context, s, _) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(s.line),
                    if (s.running) ...[
                      const SizedBox(height: 6),
                      LinearProgressIndicator(value: s.progress),
                      const SizedBox(height: 6),
                    ],
                    if (s.lastSync != null) Text('Last sync ${clock(s.lastSync!.millisecondsSinceEpoch)}', style: text.bodySmall),
                    if (s.pendingWindows > 0) Text('${s.pendingWindows} hours of audio to check or upload', style: text.bodySmall),
                    if (s.error != null) Text(s.error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    if ((_sync.logs?.pending ?? 0) > 0)
                      Text('${_sync.logs!.pending} log lines to send (web admin → Logs)', style: text.bodySmall),
                    const SizedBox(height: 12),
                    FilledButton.tonalIcon(
                      onPressed: s.running || link == null ? null : _sync.syncNow,
                      icon: const Icon(Icons.sync),
                      label: Text(s.running ? 'Syncing…' : 'Sync now'),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Audio goes up in pieces of up to ~10 minutes once it is a few minutes old, newest day first, '
                      'every 5 minutes while the app runs; Sync now also sends audio that is only seconds old. '
                      'The server transcribes it, groups it into conversations and writes the summaries; '
                      'the app shows the same text as the web.',
                      style: text.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text('Build $pendaltBuild', style: text.bodySmall),
        ],
      ),
    );
  }
}

/// Asks for the connection code. Owns its text controller: the dialog's field
/// still uses it while the route animates out, after showDialog has returned.
class _ConnectionCodeDialog extends StatefulWidget {
  final String initial;
  const _ConnectionCodeDialog({required this.initial});

  @override
  State<_ConnectionCodeDialog> createState() => _ConnectionCodeDialogState();
}

class _ConnectionCodeDialogState extends State<_ConnectionCodeDialog> {
  late final TextEditingController _field = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Connection code'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('In the web admin: Devices → create a token, then copy the connection code '
                '(https://…#pdt_…) and paste it here.'),
            const SizedBox(height: 12),
            TextField(
              controller: _field,
              autofocus: true,
              minLines: 1,
              maxLines: 3,
              decoration: const InputDecoration(border: OutlineInputBorder(), hintText: 'https://…#pdt_…'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, _field.text), child: const Text('Save')),
        ],
      );
}
