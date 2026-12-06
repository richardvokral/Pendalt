import 'package:flutter/material.dart';

import '../ble/ble_logging.dart';
import '../sync/cloud_models.dart';
import '../sync/sync_service.dart';
import 'format.dart';

/// Server statuses (web/src/lib/days.ts) as the app shows them.
const Map<String, String> _dayStatus = {
  'transcribing': 'Transcribing',
  'summarizing': 'Summarizing',
  'collecting': 'Collecting',
  'done': 'Done',
  'failed': 'Failed',
};

const Map<String, String> _conversationStatus = {
  'transcribing': 'Transcribing',
  'open': 'Still going',
  'summarizing': 'Summarizing',
  'done': 'Done',
  'empty': 'No speech',
  'failed': 'Failed',
};

Color _statusColor(BuildContext context, String status) {
  final scheme = Theme.of(context).colorScheme;
  return switch (status) {
    'done' => scheme.primaryContainer,
    'failed' => scheme.errorContainer,
    _ => scheme.surfaceContainerHighest,
  };
}

/// "Transcribing 40 %" while the server transcribes the day.
String _dayLabel(CloudDayItem d) {
  final label = _dayStatus[d.status] ?? d.status;
  final pct = d.transcribedPercent;
  return pct == null ? label : '$label $pct %';
}

Widget _pill(BuildContext context, String status, String label) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: _statusColor(context, status), borderRadius: BorderRadius.circular(10)),
      child: Text(label, style: Theme.of(context).textTheme.labelSmall),
    );

/// The days with audio: what the phone holds and what the server made of
/// it. Summaries are the server's text, the same as on the web.
class DaysScreen extends StatelessWidget {
  final SyncService sync;
  const DaysScreen({super.key, required this.sync});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Days'),
        actions: [
          ValueListenableBuilder<SyncStatus>(
            valueListenable: sync.status,
            builder: (_, s, _) => IconButton(
              tooltip: 'Sync now',
              onPressed: s.running ? null : sync.syncNow,
              icon: s.running
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync),
            ),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(24),
          child: ValueListenableBuilder<SyncStatus>(
            valueListenable: sync.status,
            builder: (context, s, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 4, left: 16, right: 16),
                  child: Text(s.line,
                      style: Theme.of(context).textTheme.labelSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                SizedBox(height: 3, child: s.running ? LinearProgressIndicator(value: s.progress) : null),
              ],
            ),
          ),
        ),
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: sync.revision,
        builder: (context, _, _) {
          final rows = sync.days;
          return RefreshIndicator(
            onRefresh: sync.syncNow,
            child: rows.isEmpty
                ? ListView(children: const [
                    Padding(
                      padding: EdgeInsets.all(32),
                      child: Text('No recordings yet. Connect the pendant on the Pendant tab; '
                          'days appear here as audio arrives.'),
                    ),
                  ])
                : ListView.separated(
                    itemCount: rows.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, i) => _DayTile(row: rows[i], sync: sync),
                  ),
          );
        },
      ),
    );
  }
}

class _DayTile extends StatelessWidget {
  final DayRow row;
  final SyncService sync;
  const _DayTile({required this.row, required this.sync});

  @override
  Widget build(BuildContext context) {
    final cloud = row.cloud;
    final local = row.local;
    final facts = <String>[
      if (cloud != null && cloud.audioMs > 0) formatDuration(cloud.audioMs) else if (local != null) '~${formatDuration(local.approxAudioMs)} on phone',
      if (cloud != null && cloud.conversationCount > 0) '${cloud.conversationCount} conversation${cloud.conversationCount == 1 ? '' : 's'}',
    ];
    final (status, label) = row.waitingUpload
        ? (sync.server == null ? ('local', 'On phone') : ('uploading', 'Uploading'))
        : cloud != null
            ? (cloud.status, _dayLabel(cloud))
            : ('local', sync.server == null ? 'On phone' : 'Uploading');
    return ListTile(
      title: Text(formatDay(row.day)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (cloud?.title != null)
            Text(cloud!.title!, style: const TextStyle(fontWeight: FontWeight.w600), maxLines: 2, overflow: TextOverflow.ellipsis),
          Text(facts.join(' · ')),
        ],
      ),
      trailing: _pill(context, status, label),
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => DayScreen(day: row.day, sync: sync, local: row))),
    );
  }
}

/// One day as the server has it: the day's summary, then each conversation
/// with its summary and transcript.
class DayScreen extends StatefulWidget {
  final String day;
  final SyncService sync;
  final DayRow local;
  const DayScreen({super.key, required this.day, required this.sync, required this.local});

  @override
  State<DayScreen> createState() => _DayScreenState();
}

class _DayScreenState extends State<DayScreen> {
  CloudDay? _day;
  bool _loading = true;
  bool _notOnServer = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.sync.cachedDay(widget.day).then((d) {
      if (mounted && d != null) setState(() => _day = d);
    });
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    try {
      final d = await widget.sync.fetchDay(widget.day);
      if (!mounted) return;
      setState(() {
        _day = d ?? _day;
        _notOnServer = d == null;
        _error = null;
      });
    } catch (e) {
      Logger.warning('DayScreen: fetching ${widget.day} failed: $e');
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _summarizeNow() async {
    try {
      await widget.sync.summarizeDay(widget.day);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Requested. The summary takes a minute or two; pull down to refresh.')));
      await _refresh();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Failed: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = _day;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(formatDay(widget.day)),
        bottom: _loading ? const PreferredSize(preferredSize: Size.fromHeight(4), child: LinearProgressIndicator()) : null,
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_error != null) Text('Could not refresh: $_error', style: TextStyle(color: Theme.of(context).colorScheme.error)),
            if (d == null && !_loading)
              Text(_notOnServer
                  ? widget.sync.server == null
                      ? 'This day is only on the phone. Add the server in Settings to get summaries.'
                      : 'The server has nothing for this day yet; its audio is being uploaded.'
                  : 'Not loaded yet.'),
            if (widget.local.local != null)
              Text('On the phone: ~${formatDuration(widget.local.local!.approxAudioMs)} of audio, '
                  '${clock(widget.local.local!.firstMs)}–${clock(widget.local.local!.lastMs)}'
                  '${widget.local.waitingUpload ? ' (uploading)' : ''}', style: text.bodySmall),
            if (d != null) ...[
              const SizedBox(height: 8),
              Row(children: [
                _pill(context, d.status, _dayLabel(d)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${formatDuration(d.audioMs)} · ${d.chunksTranscribed}/${d.chunksTotal} pieces transcribed'
                    '${d.chunksFailed > 0 ? ' · ${d.chunksFailed} failed' : ''}',
                    style: text.bodySmall,
                  ),
                ),
              ]),
              if (d.status == 'collecting')
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('The day summary is written after midnight.', style: text.bodySmall),
                ),
              const SizedBox(height: 16),
              Text('Day summary', style: text.titleMedium),
              const SizedBox(height: 4),
              if (d.title != null) Text(d.title!, style: text.titleLarge),
              if (d.summary != null)
                SelectableText(d.summary!)
              else
                Text('No summary yet.', style: text.bodyMedium?.copyWith(fontStyle: FontStyle.italic)),
              if (d.stale) Text('Being updated: new audio arrived since this summary.', style: text.bodySmall),
              if (d.error != null && d.status == 'failed')
                Text(d.error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              if (d.status != 'done' && d.status != 'transcribing')
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(onPressed: _summarizeNow, icon: const Icon(Icons.summarize), label: const Text('Summarize now')),
                ),
              const SizedBox(height: 16),
              Text('Conversations (${d.conversations.length})', style: text.titleMedium),
              for (final c in d.conversations) _ConversationCard(c: c),
            ],
          ],
        ),
      ),
    );
  }
}

class _ConversationCard extends StatelessWidget {
  final CloudConversation c;
  const _ConversationCard({required this.c});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Text('${clock(c.startMs)}–${clock(c.endMs)}', style: text.labelLarge),
              const SizedBox(width: 8),
              _pill(context, c.status, _conversationStatus[c.status] ?? c.status),
            ]),
            if (c.title != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(c.title!, style: text.titleSmall)),
            if (c.summary != null) Padding(padding: const EdgeInsets.only(top: 4), child: SelectableText(c.summary!)),
            if (c.stale) Text('Being updated: the conversation changed since this summary.', style: text.bodySmall),
            if (c.error != null && c.status == 'failed') Text(c.error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            if (c.transcript.isNotEmpty)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('Transcript (${c.transcript.length} pieces)', style: text.bodySmall),
                children: [
                  for (final t in c.transcript)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: SelectableText('[${clock(t.startMs)}] ${t.text ?? '(${t.status})'}'),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
