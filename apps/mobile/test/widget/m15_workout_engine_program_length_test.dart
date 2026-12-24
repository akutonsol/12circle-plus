import 'dart:convert';

import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M15 · workout engine (round 2, finding 4): an engine-generated program was
// saved with no `duration_weeks`, so the column default (12, migration 001:76)
// was stored whatever the coach chose in the Program Designer (4/8/12/16/24).
// Programs then read "12 wks", the Week picker stopped at 12, and the client
// page said "Program complete" in week 13 of a 16-week plan — while the engine
// RPCs (094/095/127/177) read the plan's own `duration_weeks`.

const _uid = '00000000-0000-4000-8000-0000000015a1';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified (coach_first_day_truth_test's harness).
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
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

/// Answers the program insert with an id; records its body.
class _Server extends http.BaseClient {
  Map<String, dynamic>? programBody;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (u.path.endsWith('/workout_programs') && request.method == 'POST') {
      programBody = (jsonDecode((request as http.Request).body) as Map)
          .cast<String, dynamic>();
      return _json({...programBody!, 'id': 'prog-1'}, 201, request);
    }
    return _json(null, 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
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

  setUp(() => server.programBody = null);

  for (final weeks in [4, 16, 24]) {
    test('a $weeks-week engine program is saved as $weeks weeks', () async {
      final id = await CoachProgramService().createEngineProgram(
          {'program_type': 'hypertrophy', 'duration_weeks': weeks},
          {'duration_weeks': weeks, 'weeks': const []});
      expect(id, 'prog-1');
      expect(server.programBody?['duration_weeks'], weeks,
          reason: 'THE defect: no duration was sent, and 12 was stored');
    });
  }

  test("the plan's own length is the one stored (the engine reads it)",
      () async {
    await CoachProgramService().createEngineProgram(
        {'program_type': 'strength', 'duration_weeks': 16},
        {'duration_weeks': 8});
    expect(server.programBody?['duration_weeks'], 8);
    expect(server.programBody?['name'], 'strength · 8wk',
        reason: 'batch-3 review: the name said 16wk over an 8-week program');
  });

  test("a plan length that is not a whole number falls back to the coach's",
      () async {
    await CoachProgramService().createEngineProgram(
        {'program_type': 'strength', 'duration_weeks': 16},
        {'duration_weeks': '16'});
    expect(server.programBody?['duration_weeks'], 16);
  });

  test('control: with no length anywhere, none is sent (the default stands)',
      () async {
    final id = await CoachProgramService()
        .createEngineProgram({'program_type': 'strength'}, {'weeks': const []});
    expect(id, 'prog-1');
    expect(server.programBody, isNot(contains('duration_weeks')));
    expect(server.programBody?['engine_generated'], isTrue);
  });
}
