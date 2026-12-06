import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// The web backend's address and this phone's device token, from the
/// connection code the admin shows (Devices → create a token):
/// `https://host#pdt_…`.
class ServerLink {
  final Uri base;
  final String token;
  const ServerLink(this.base, this.token);

  static final RegExp _token = RegExp(r'^pdt_[A-Za-z0-9_-]{20,}$');

  /// Null if [code] is not a connection code.
  static ServerLink? parse(String code) {
    final i = code.trim().lastIndexOf('#');
    if (i < 0) return null;
    final url = code.trim().substring(0, i);
    final token = code.trim().substring(i + 1);
    final base = Uri.tryParse(url);
    if (base == null || !(base.scheme == 'https' || base.scheme == 'http') || base.host.isEmpty) return null;
    if (!_token.hasMatch(token)) return null;
    return ServerLink(Uri(scheme: base.scheme, host: base.host, port: base.hasPort ? base.port : null), token);
  }

  /// For showing: the host and the token's first characters.
  String get label => '${base.host} · ${token.substring(0, 10)}…';

  Map<String, dynamic> toJson() => {'url': base.toString(), 'token': token};
  static ServerLink? fromJson(Object? j) {
    if (j is! Map) return null;
    final url = j['url'], token = j['token'];
    if (url is! String || token is! String) return null;
    return parse('$url#$token');
  }
}

/// An HTTP error from the backend, or no answer at all ([status] null).
class ApiException implements Exception {
  final int? status;
  final String message;
  const ApiException(this.status, this.message);

  /// The server refused this request for good (bad chunk, too big): retrying
  /// the same request won't help.
  bool get rejected => status == 400 || status == 413 || status == 422;

  /// The token is wrong or revoked.
  bool get unauthorized => status == 401;

  @override
  String toString() => status == null ? message : 'HTTP $status: $message';
}

/// Result of uploading one chunk.
class UploadResult {
  final String id;

  /// 'new', or 'exists' for audio the server already had.
  final String status;
  final String day;
  final int replaced;
  const UploadResult(this.id, this.status, this.day, this.replaced);
}

/// The phone's side of the web backend's device API (`web/src/app/api/v1`).
class PendaltApi {
  final ServerLink link;
  final http.Client _client;

  PendaltApi(this.link, {http.Client? client}) : _client = client ?? http.Client();

  void close() => _client.close();

  Map<String, String> get _auth => {'Authorization': 'Bearer ${link.token}'};
  Uri _url(String path, [Map<String, String>? query]) =>
      link.base.replace(path: path, queryParameters: query);

  /// Checks the token; returns the device's name on the server.
  Future<String> ping() async {
    final j = await _json(() => _client.get(_url('/api/v1/ping'), headers: _auth), const Duration(seconds: 30));
    return (j['device'] as String?) ?? '?';
  }

  /// Uploads one piece of audio (Ogg Opus) with its times.
  Future<UploadResult> uploadChunk({
    required int startMs,
    required int endMs,
    required int frames,
    required int audioMs,
    required Uint8List ogg,
  }) async {
    final url = _url('/api/v1/chunks', {
      'startMs': '$startMs',
      'endMs': '$endMs',
      'frames': '$frames',
      'audioMs': '$audioMs',
    });
    final j = await _json(
      () => _client.post(url, headers: {..._auth, 'Content-Type': 'audio/ogg'}, body: ogg),
      const Duration(minutes: 2),
    );
    return UploadResult(j['id'] as String, j['status'] as String, j['day'] as String, (j['replaced'] as num?)?.toInt() ?? 0);
  }

  /// All days the server has, newest first (`{timezone, days: […]}`).
  Future<Map<String, dynamic>> listDays() =>
      _json(() => _client.get(_url('/api/v1/days'), headers: _auth), const Duration(seconds: 60));

  /// One day in full, or null if the server has no audio for it.
  Future<Map<String, dynamic>?> getDay(String day) async {
    try {
      return await _json(() => _client.get(_url('/api/v1/days/$day'), headers: _auth), const Duration(seconds: 60));
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  /// Sends log lines (`{at, level, message}`) to the server's logs table;
  /// [app] (build, OS) goes with each. Returns how many it stored.
  Future<int> sendLogs(List<Map<String, Object?>> entries, {Map<String, Object?> app = const {}}) async {
    final j = await _json(
      () => _client.post(
        _url('/api/v1/logs'),
        headers: {..._auth, 'Content-Type': 'application/json'},
        body: jsonEncode({if (app.isNotEmpty) 'app': app, 'entries': entries}),
      ),
      const Duration(seconds: 60),
    );
    return (j['stored'] as num?)?.toInt() ?? 0;
  }

  /// Asks for the day's summary now instead of after midnight.
  Future<void> summarizeDay(String day) async {
    await _json(() => _client.post(_url('/api/v1/days/$day/summarize'), headers: _auth), const Duration(seconds: 60));
  }

  Future<Map<String, dynamic>> _json(Future<http.Response> Function() send, Duration timeout) async {
    http.Response res;
    try {
      res = await send().timeout(timeout);
    } on TimeoutException {
      throw ApiException(null, 'no answer from ${link.base.host} within ${timeout.inSeconds} s');
    } on SocketException catch (e) {
      throw ApiException(null, 'cannot reach ${link.base.host}: ${e.message}');
    } on http.ClientException catch (e) {
      throw ApiException(null, 'cannot reach ${link.base.host}: ${e.message}');
    }
    Object? body;
    try {
      body = res.body.isEmpty ? null : jsonDecode(utf8.decode(res.bodyBytes));
    } on FormatException {
      body = null;
    }
    if (res.statusCode >= 200 && res.statusCode < 300 && body is Map<String, dynamic>) return body;
    final error = body is Map && body['error'] is String
        ? body['error'] as String
        : res.statusCode >= 200 && res.statusCode < 300
            ? 'unexpected answer (not JSON)'
            : (res.reasonPhrase ?? 'request failed');
    throw ApiException(res.statusCode, error);
  }
}
