import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M15 · assigning a program retired the client's current one BEFORE the new
// one was saved.
//
// `assignProgram` sent `update status='replaced' where client_id = … and
// status = 'active'` and only then the insert. When the insert failed (offline,
// a policy refusal, a constraint) the old assignment was already gone: the
// client was left with NO program — Home and Train empty — while the coach was
// told "Couldn't assign the program", which reads as "nothing changed".
//
// Now the new assignment is saved first and only the client's OTHER active
// rows are retired (`id <> new`). Every reader takes the newest active row
// (DD-B1), so the instant with two active rows shows the new program.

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

/// One write to `workout_program_assignments`.
typedef _Write = ({String method, Map<String, String> query, Object? body});

/// Answers like PostgREST. The assignment insert answers [insertStatus] with
/// [insertRows]; everything else succeeds.
class _Server extends http.BaseClient {
  int insertStatus = 201;
  int retireStatus = 200;
  /// When set, the retire waits on it.
  Completer<void>? retireHold;
  int notices = 0;
  List<Map<String, Object?>> insertRows = const [];
  final writes = <_Write>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (u.path.endsWith('/workout_program_assignments') && request.method != 'GET') {
      final body = request is http.Request && request.body.isNotEmpty
          ? jsonDecode(request.body)
          : null;
      writes.add((method: request.method, query: u.queryParameters, body: body));
      if (request.method == 'POST') {
        return insertStatus >= 400
            ? _json({'message': 'insert refused', 'code': '42501'}, insertStatus, request)
            : _json(insertRows, insertStatus, request);
      }
      if (request.method == 'PATCH' && retireHold != null) await retireHold!.future;
      if (request.method == 'PATCH' && retireStatus >= 400) {
        return _json({'message': 'retire failed', 'code': 'XX000'}, retireStatus, request);
      }
    }
    if (u.path.endsWith('/notifications') && request.method == 'POST') notices++;
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late _Server server;
  late List<AppFailure> failures;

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

  setUp(() {
    server.writes.clear();
    server.insertStatus = 201;
    server.retireStatus = 200;
    server.retireHold = null;
    server.notices = 0;
    server.insertRows = const [];
    failures = [];
    setFailureSink(failures.add);
  });

  tearDown(resetFailureSink);

  test('the new assignment fails to save: the current one is not retired, and the '
      'coach is told it failed', () async {
    server.insertStatus = 500;
    await expectLater(CoachProgramService().assignProgram('program-new', 'client-1'),
        throwsA(isA<PostgrestException>()),
        reason: "the Assign sheet's catch turns this into \"Couldn't assign the "
            'program — check your connection and try again."');
    expect([for (final w in server.writes) w.method], ['POST'],
        reason: "THE defect: status 'replaced' was sent before the insert, so a failed "
            'insert left the client with no program');
  });

  test('the new assignment saved: only the client\'s OTHER active rows are retired, '
      'after it', () async {
    server.insertRows = [
      {'id': 'assignment-new'},
    ];
    await CoachProgramService().assignProgram('program-new', 'client-1');
    expect([for (final w in server.writes) w.method], ['POST', 'PATCH'],
        reason: 'THE defect: the old assignment was retired before the new one was saved');
    final insert = server.writes.first;
    expect(insert.body, containsPair('program_id', 'program-new'));
    expect(insert.body, containsPair('client_id', 'client-1'));
    expect(insert.body, containsPair('status', 'active'));
    final retire = server.writes.last;
    expect(retire.body, {'status': 'replaced'});
    // Today's filters, plus the one that spares the row just saved.
    expect(retire.query, {
      'client_id': 'eq.client-1',
      'status': 'eq.active',
      'id': 'neq.assignment-new',
    });
  });

  test('a saved insert whose row is not returned retires nothing (it cannot be told '
      'from the rows to retire), and says so', () async {
    server.insertRows = const [];
    await CoachProgramService().assignProgram('program-new', 'client-1');
    expect([for (final w in server.writes) w.method], ['POST'],
        reason: 'an unfiltered retire would retire the new assignment with the old');
    expect(failures.map((f) => f.origin),
        contains('CoachProgramService.assignProgram.retire'));
  });

  // Independent review 1 / security review F4: the insert-first order moved
  // the misreport to the other side. A retire that failed after the new
  // assignment was saved threw, so the coach read "Couldn't assign the
  // program" for a program that WAS assigned (newest wins), and a retry
  // inserted a second active row.
  test('the retire fails after the new assignment saved: not a failed assign; '
      'recorded', () async {
    server
      ..insertRows = [
        {'id': 'assignment-new'},
      ]
      ..retireStatus = 500;
    await CoachProgramService().assignProgram('program-new', 'client-1');
    expect([for (final w in server.writes) w.method], ['POST', 'PATCH'],
        reason: 'guard the premise: saved, then the retire was tried');
    expect(failures.map((f) => f.origin),
        contains('CoachProgramService.assignProgram.retire'),
        reason: 'the older assignment is still active: recorded, not thrown');
  });

  test('control: an assignment saved and retired notifies the client once', () async {
    server.insertRows = [
      {'id': 'assignment-new'},
    ];
    await CoachProgramService().assignProgram('program-new', 'client-1');
    expect(server.notices, 1);
  });

  // Security review F3 (mission 15): the notice went out after the retire's
  // await with no account check, so an account that signed in meanwhile sent
  // it. Kept LAST: it signs the coach out.
  test('the account changes while the retire is out: the client is not notified '
      'by whoever is signed in now', () async {
    server
      ..insertRows = [
        {'id': 'assignment-new'},
      ]
      ..retireHold = Completer<void>();
    final assigning = CoachProgramService().assignProgram('program-new', 'client-1');
    for (var i = 0; i < 50 && server.writes.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect([for (final w in server.writes) w.method], ['POST', 'PATCH'],
        reason: 'guard the premise: the retire is out');
    await Supabase.instance.client.auth.signOut();
    server.retireHold!.complete();
    await assigning;

    expect(server.notices, 0,
        reason: 'THE defect: the notice would go out as the account now signed in');
    expect(failures.map((f) => f.origin),
        contains('CoachProgramService.assignProgram.notify'));
  });
}
