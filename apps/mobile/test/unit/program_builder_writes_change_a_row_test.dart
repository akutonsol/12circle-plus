import 'dart:convert';

import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// DD-F6 (deep-dive 2026-12-02, QAX-ERR-02). The Program Builder's update and
// delete writes did not ask which rows they changed. RLS answers a row the
// coach may not change (or one already deleted elsewhere) with 0 rows and no
// error, and that was reported as done -- a "deleted" program closed the
// builder while it still existed.

const _uid = '00000000-0000-4000-8000-0000000001f6';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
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
  Future<void> setItem({required String key, required String value}) async => _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

class _Server extends http.BaseClient {
  bool matchRow = true;
  final asked = <String>[];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    asked.add('${request.method} ${request.url.path.split('/').last} select=${request.url.queryParameters['select']}');
    final body = matchRow ? '[{"id":"x"}]' : '[]';
    return http.StreamedResponse(Stream.value(utf8.encode(body)), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  // What each write must send: its method, its table, and select=id (so the
  // server says which rows changed).
  const expected = {
    'updateProgram': 'PATCH workout_programs select=id',
    'deleteProgram': 'DELETE workout_programs select=id',
    'updateWorkout': 'PATCH program_workouts select=id',
    'deleteWorkout': 'DELETE program_workouts select=id',
  };
  final writes = <String, Future<void> Function(CoachProgramService)>{
    'updateProgram': (s) => s.updateProgram('p1', {'name': 'x'}),
    'deleteProgram': (s) => s.deleteProgram('p1'),
    'updateWorkout': (s) => s.updateWorkout('w1', {'title': 'x'}),
    'deleteWorkout': (s) => s.deleteWorkout('w1'),
  };

  for (final e in writes.entries) {
    test('${e.key} that changes no row is a failure, not a success', () async {
      server.matchRow = false;
      await expectLater(e.value(CoachProgramService()), throwsA(isA<StateError>()),
          reason: 'THE defect: a 0-row ${e.key} was reported as done');
    });
    test('control: ${e.key} that changes its row succeeds', () async {
      server.matchRow = true;
      server.asked.clear();
      await e.value(CoachProgramService());
      expect(server.asked, [expected[e.key]],
          reason: 'the write names its table and asks which rows it changed');
    });
  }
}
