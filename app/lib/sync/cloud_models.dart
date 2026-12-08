/// The server's views of days and conversations (`web/src/lib/days.ts`), so
/// the app shows exactly what the web admin shows. Parsed leniently: a field
/// the server adds later is ignored, a missing one reads as empty.
library;

int _int(Object? v) => v is num ? v.toInt() : 0;
int? _intOrNull(Object? v) => v is num ? v.toInt() : null;
String? _str(Object? v) => v is String ? v : null;

class CloudDayItem {
  final String day;
  final String? title;

  /// transcribing | summarizing | collecting | done | failed
  final String status;
  final int audioMs;
  final int chunkCount;
  final int conversationCount;
  final int? startMs;
  final int? endMs;

  /// Changes whenever anything shown for the day changes.
  final String updatedAt;

  /// Transcription progress (pieces of audio).
  final int chunksTotal;
  final int chunksTranscribed;
  final int chunksPending;
  final int chunksFailed;

  /// How far transcription is, 0–100, while the day is transcribing.
  int? get transcribedPercent =>
      status == 'transcribing' && chunksTotal > 0 ? (100 * chunksTranscribed) ~/ chunksTotal : null;

  CloudDayItem.fromJson(Map<String, dynamic> j)
      : day = _str(j['day']) ?? '',
        title = _str(j['title']),
        status = _str(j['status']) ?? 'unknown',
        audioMs = _int(j['audioMs']),
        chunkCount = _int(j['chunkCount']),
        conversationCount = _int(j['conversationCount']),
        startMs = _intOrNull(j['startMs']),
        endMs = _intOrNull(j['endMs']),
        updatedAt = _str(j['updatedAt']) ?? '',
        chunksTotal = _int((j['chunks'] as Map?)?['total']),
        chunksTranscribed = _int((j['chunks'] as Map?)?['transcribed']),
        chunksPending = _int((j['chunks'] as Map?)?['pending']),
        chunksFailed = _int((j['chunks'] as Map?)?['failed']);
}

class CloudDayList {
  final String timezone;
  final List<CloudDayItem> days;

  /// When the server next has work (epoch ms): at or before the time of the
  /// answer, it is working now; later, it needs no call before then unless
  /// there is new audio; null, none until there is.
  final int? nextCheckAt;

  /// The server says when to come back ([nextCheckAt]). An older server
  /// doesn't: then every pass asks it, as before.
  final bool tellsWhenToCheck;

  CloudDayList.fromJson(Map<String, dynamic> j)
      : timezone = _str(j['timezone']) ?? '',
        days = [
          for (final d in (j['days'] is List ? j['days'] as List : const []))
            if (d is Map<String, dynamic>) CloudDayItem.fromJson(d),
        ],
        nextCheckAt = _intOrNull(j['nextCheckAt']),
        tellsWhenToCheck = j.containsKey('nextCheckAt');
}

class TranscriptPiece {
  final int startMs;
  final int endMs;
  final String? text;
  final String status;

  TranscriptPiece.fromJson(Map<String, dynamic> j)
      : startMs = _int(j['startMs']),
        endMs = _int(j['endMs']),
        text = _str(j['text']),
        status = _str(j['status']) ?? '';
}

class CloudConversation {
  final String id;
  final int startMs;
  final int endMs;
  final String? title;
  final String? summary;

  /// transcribing | open | summarizing | done | empty | failed
  final String status;

  /// The summary is older than the conversation; a new one is coming.
  final bool stale;
  final String? model;
  final String? error;
  final List<TranscriptPiece> transcript;

  CloudConversation.fromJson(Map<String, dynamic> j)
      : id = _str(j['id']) ?? '',
        startMs = _int(j['startMs']),
        endMs = _int(j['endMs']),
        title = _str(j['title']),
        summary = _str(j['summary']),
        status = _str(j['status']) ?? 'unknown',
        stale = j['stale'] == true,
        model = _str(j['model']),
        error = _str(j['error']),
        transcript = [
          for (final t in (j['transcript'] is List ? j['transcript'] as List : const []))
            if (t is Map<String, dynamic>) TranscriptPiece.fromJson(t),
        ];
}

class CloudDay extends CloudDayItem {
  final String timezone;
  final String? summary;
  final bool stale;
  final String? model;
  final String? error;
  final List<CloudConversation> conversations;

  CloudDay.fromJson(super.j)
      : timezone = _str(j['timezone']) ?? '',
        summary = _str(j['summary']),
        stale = j['stale'] == true,
        model = _str(j['model']),
        error = _str(j['error']),
        conversations = [
          for (final c in (j['conversations'] is List ? j['conversations'] as List : const []))
            if (c is Map<String, dynamic>) CloudConversation.fromJson(c),
        ],
        super.fromJson();
}
