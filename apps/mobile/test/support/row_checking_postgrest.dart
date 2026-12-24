import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

/// A signed-in Supabase backed by a fake PostgREST that behaves like the real
/// one about WRITES: a PATCH/POST that does not ask for rows back
/// (`select=` absent) gets `204` with no body — exactly what a 0-row update
/// looks like too. So code that does not request its row back cannot tell
/// "changed" from "changed nothing", and the tests can see that.
///
/// P0-FL-9 (updates that report success without verifying a changed row).

enum WriteMode {
  /// The write matched one row and returns it when asked.
  oneRow,

  /// RLS (or a wrong id) filtered the write to nothing: `200 []` when rows
  /// were asked for, `204` otherwise.
  zeroRows,

  /// The server refused it: `500` (a PostgrestException, NOT a network error).
  serverError,

  /// The request never reached the server (http.ClientException).
  network,
}

class RowCheckingPostgrest extends http.BaseClient {
  RowCheckingPostgrest(this.uid);

  final String uid;
  WriteMode mode = WriteMode.oneRow;

  /// Answers to reads, by table name (`/rest/v1/<table>`). A map answers a
  /// single-object read; it is wrapped in a list for a list read.
  final Map<String, Object> reads = {};

  /// Every non-GET request: `METHOD /path?query body`.
  final writes = <String>[];

  /// M24 · M23-R2-ROWCHK · storage objects (`<path>` in its bucket) a batch
  /// sign signs; any other path is answered as storage answers a missing one.
  final signable = <String>{};

  /// When set, every write is recorded at once but not answered until this
  /// completes — a save "in flight".
  Completer<void>? gate;

  /// When set, [mode] applies only to writes this accepts (it is given the
  /// recorded `METHOD /path?query body` line); every other write behaves as
  /// [WriteMode.oneRow]. Lets a test fail ONE of several writes — e.g. one
  /// phase of a two-phase save — so each one's own check is exercised.
  bool Function(String write)? modeAppliesTo;

  void reset() {
    gate = null;
    modeAppliesTo = null;
    mode = WriteMode.oneRow;
    reads.clear();
    writes.clear();
    signable.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final body = request is http.Request ? request.body : '';
    if (path.contains('/auth/v1/logout')) {
      return http.StreamedResponse(const Stream.empty(), 204, request: request);
    }
    if (request.method == 'PATCH' || request.method == 'POST') {
      final line = '${request.method} $path?${request.url.query} $body';
      writes.add(line);
      if (gate != null) await gate!.future;
      final asksForRows = request.url.queryParameters.containsKey('select');
      final applies = modeAppliesTo?.call(line) ?? true;
      switch (applies ? mode : WriteMode.oneRow) {
        case WriteMode.network:
          throw http.ClientException('Connection refused', request.url);
        case WriteMode.serverError:
          return _json({'message': 'refused', 'code': 'XX000'}, 500, request);
        case WriteMode.zeroRows:
          return asksForRows
              ? _json([], 200, request)
              : http.StreamedResponse(const Stream.empty(), 204,
                  request: request);
        case WriteMode.oneRow:
          final signed = _batchSign(path, body);
          if (signed != null) return _json(signed, 200, request);
          return asksForRows
              ? _json([
                  {'id': 'row-1'}
                ], 200, request)
              : http.StreamedResponse(const Stream.empty(), 204,
                  request: request);
      }
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    final table = path.split('/').last;
    final answer = reads[table];
    // M23 R2 · a count (`Prefer: count=…`; `.count()` sends it as a HEAD) is
    // answered as PostgREST answers it: how many rows the read matches, in
    // Content-Range — `0-(n-1)/n`, or `*/0` when none — and a HEAD has no
    // body. The rows counted are the ones a read of [table] is answered with.
    if (request.headers['Prefer']?.contains('count=') ?? false) {
      final n = answer is Map ? 1 : (answer is List ? answer.length : 0);
      final headers = {
        'content-type': 'application/json',
        'content-range': n == 0 ? '*/0' : '0-${n - 1}/$n',
      };
      if (request.method == 'HEAD') {
        return http.StreamedResponse(const Stream.empty(), 200,
            request: request, headers: headers);
      }
      final body = answer is Map
          ? (single ? answer : [answer])
          : (answer is List ? answer : (single ? null : []));
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: request, headers: headers);
    }
    if (answer is Map) return _json(single ? answer : [answer], 200, request);
    if (answer is List) return _json(answer, 200, request);
    return _json(single ? null : [], 200, request);
  }

  /// M24 · M23-R2-ROWCHK · storage's batch sign (`createSignedUrlsResult`:
  /// one POST to `/storage/v1/object/sign/<bucket>` with `{paths}`), answered
  /// as storage answers it: `200`, one entry per path, signed if it is in
  /// [signable], else storage-api's missing answer. It was the generic empty
  /// `204`, which storage never sends, so the request failed. Null for any
  /// other write, which is answered exactly as before.
  List<Map<String, Object?>>? _batchSign(String path, String body) {
    const prefix = '/storage/v1/object/sign/';
    if (!path.startsWith(prefix)) return null;
    final bucket = path.substring(prefix.length);
    if (bucket.isEmpty || bucket.contains('/')) return null;
    final json = body.isEmpty ? null : jsonDecode(body);
    final paths = json is Map ? json['paths'] : null;
    if (paths is! List) return null;
    return [
      for (final p in paths.cast<String>())
        signable.contains(p)
            ? {
                'path': p,
                'signedURL': '/object/sign/$bucket/$p?token=t',
                'error': null
              }
            : {
                'path': p,
                'signedURL': null,
                'error': storageObjectMissingError
              },
    ];
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

class _SeededSession extends LocalStorage {
  _SeededSession(this.uid);
  final String uid;

  String _jwt() {
    final exp =
        DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
            1000;
    return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
        '${_b64({
          'sub': uid,
          'role': 'authenticated',
          'exp': exp,
          'aud': 'authenticated'
        })}.'
        'not-verified-client-side';
  }

  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

/// Signs [server]'s seeded member back in, from the same seeded session (no
/// request is made: it has not expired). For a test that signs them out, so
/// the cases after it in the file — or before it, in a random order — start
/// signed in (M18 · review_post PT-6).
Future<void> restoreSeededSession(RowCheckingPostgrest server) async {
  final session = await _SeededSession(server.uid).accessToken();
  await Supabase.instance.client.auth.recoverSession(session!);
}

/// Initialises the Supabase singleton against [server] with a seeded session.
/// Unroutable URL: nothing can reach a real service.
Future<void> initSignedInSupabase(RowCheckingPostgrest server) =>
    Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(server.uid),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
