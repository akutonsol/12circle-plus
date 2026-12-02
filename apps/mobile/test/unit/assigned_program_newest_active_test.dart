import 'dart:convert';

import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// DD-B1 (deep-dive 2026-12-02). A client can hold two `active` program
// assignments: CoachProgramService.assignProgram "replaces" the active rows it
// can SEE (RLS: coach_id = auth.uid()), so coach B assigning after coach A --
// or after the self-guided generator (coach_id null) -- inserts a second
// active row. getMyAssignedProgram read them with `.maybeSingle()`, which
// throws on more than one row: Home and Train lost the program permanently.

const _uid = '00000000-0000-4000-8000-0000000001b1';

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

/// Answers like PostgREST: filters on status, honours `order=assigned_at.desc`
/// and `limit=`.
class _Server extends http.BaseClient {
  List<Map<String, Object?>> assignments = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    if (request.url.path.endsWith('/workout_program_assignments')) {
      var rows = assignments.where((r) => 'eq.${r['status']}' == q['status']).toList();
      if ((q['order'] ?? '').startsWith('assigned_at.desc')) {
        rows.sort((a, b) => (b['assigned_at'] as String).compareTo(a['assigned_at'] as String));
      }
      final limit = int.tryParse(q['limit'] ?? '');
      if (limit != null) rows = rows.take(limit).toList();
      return _json(rows, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

Map<String, Object?> _asg(String id, String? coach, String program, String at) => {
      'id': id,
      'client_id': _uid,
      'coach_id': coach,
      'program_id': program,
      'status': 'active',
      'start_date': '2026-11-30',
      'current_week': 1,
      'assigned_at': at,
      'workout_programs': {'id': program, 'duration_weeks': 4},
    };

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

  test('two active assignments (self plan, then a coach\'s): the newest is read, nothing throws', () async {
    server.assignments = [
      _asg('a-self', null, 'prog-self', '2026-11-01T09:00:00Z'),
      _asg('a-coachB', 'coach-b', 'prog-coach-b', '2026-12-01T09:00:00Z'),
    ];
    final program = await CoachProgramService().getMyAssignedProgram();
    expect(program?['program_id'], 'prog-coach-b',
        reason: 'THE defect: .maybeSingle() over two active rows threw, so the '
            "client's program cards failed permanently");
  });

  test('order does not depend on how the rows are stored', () async {
    server.assignments = [
      _asg('a-coachB', 'coach-b', 'prog-coach-b', '2026-12-01T09:00:00Z'),
      _asg('a-coachA', 'coach-a', 'prog-coach-a', '2026-10-01T09:00:00Z'),
    ];
    final program = await CoachProgramService().getMyAssignedProgram();
    expect(program?['program_id'], 'prog-coach-b');
  });

  test('control: one active assignment is read as before; none is null', () async {
    server.assignments = [_asg('a1', 'coach-a', 'prog-a', '2026-11-01T09:00:00Z')];
    expect((await CoachProgramService().getMyAssignedProgram())?['program_id'], 'prog-a');
    server.assignments = [];
    expect(await CoachProgramService().getMyAssignedProgram(), isNull);
  });
}
