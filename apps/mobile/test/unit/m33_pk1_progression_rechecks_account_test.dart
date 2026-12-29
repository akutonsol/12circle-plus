import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 33 · PK-1 · survey D6: `WorkoutService.getExerciseProgression`
// reads the member's sets by name, then (when they carry a library key) by
// key, then the legacy unkeyed sets of the key's other spellings. It checked
// the account nowhere between those reads: when B signed in (or A signed out)
// while one was out, the next went out with B's token, still filtered on A's
// user id and A's exercise keys. The answer was thrown away
// (`exerciseProgressionProvider` watches `currentUserProvider`), but the read
// itself went out as another account — the "check around every await" rule
// (`readAsClientPageOwner`, M24 compliance `stillMine`, M32 OW-2).
//
// Now the service stops (throws, recorded) before each later read and each
// later page once the account it started for has left.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the server
// logs WHO sent each request and can hold one).
// HOW TO SEE IT FAIL: workout_service.dart at 4855354
// (logs eng_pk1_d6_before.*).

const _logged = '2026-12-01T10:00:00Z';

bool _sets(Sent s) => s.method == 'GET' && s.table == 'workout_set_logs';

/// The first read: the member's sets under the asked name.
bool _byName(Sent s) => _sets(s) && s.query.contains('exercise_name=eq.Squat');

/// The second read: every set under the name's library key.
bool _byKey(Sent s) =>
    _sets(s) && s.query.contains('library_exercise_id=in.');

/// The third read: legacy (unkeyed) sets of the key's other spellings.
bool _legacy(Sent s) =>
    _sets(s) &&
    s.query.contains('exercise_name=in.') &&
    s.query.contains('library_exercise_id=is.null');

// Mission 34 · EC · QA-A #1: the checks INSIDE `_readWithKey` -- before a
// later page of a read (`beforeNextPage: stillMine`) and before the read
// repeated without the key column after a 42703 answer (a database before
// migration 227) -- had no test. [_ProgressionServer] adds the 42703 answer;
// the 1000-row tests fill a whole first page (`postgrestMaxRows`), so the
// read asks for a next one. (This fake ignores the asked range and would
// answer the same page again; the read never gets that far as A here, and a
// next page sent as B is exactly what the tests catch.)

/// [CoachToolsServer] that, while [noKeyColumn] is set, answers every read
/// selecting `library_exercise_id` as a database without that column does:
/// PostgREST's 400 with code 42703 naming the column. The request is logged
/// and held as usual first (the answer replaces the one it would have had).
class _ProgressionServer extends CoachToolsServer {
  bool noKeyColumn = false;

  @override
  void reset() {
    super.reset();
    noKeyColumn = false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await super.send(request);
    final u = request.url;
    if (noKeyColumn &&
        request.method == 'GET' &&
        u.path.endsWith('/workout_set_logs') &&
        (u.queryParameters['select'] ?? '').contains('library_exercise_id')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'code': '42703',
            'message':
                'column workout_set_logs.library_exercise_id does not exist',
            'details': null,
            'hint': null,
          }))),
          400,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return answer;
  }
}

/// A selects `library_exercise_id` (the first try of `_readWithKey`).
bool _keyed(Sent s) => s.query.contains('library_exercise_id');

/// A full first page (1000 rows) of A's Squat sets, with no library key.
List<Map<String, Object?>> _fullPage() => [
      for (var i = 0; i < 1000; i++)
        {
          'id': 'p-${i.toString().padLeft(4, '0')}',
          'user_id': memberA,
          'exercise_name': 'Squat',
          'weight_kg': 100,
          'reps': 5,
          'logged_at': _logged,
          'completed': true,
        },
    ];

void main() {
  final server = _ProgressionServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    server.tables['workout_set_logs'] = [
      {
        'id': 'set-1',
        'user_id': memberA,
        'exercise_name': 'Squat',
        'weight_kg': 100,
        'reps': 5,
        'logged_at': _logged,
        'completed': true,
        'library_exercise_id': 'lib-squat',
      },
      {
        // The same exercise under another spelling: makes the legacy read.
        'id': 'set-2',
        'user_id': memberA,
        'exercise_name': 'Back Squat',
        'weight_kg': 110,
        'reps': 3,
        'logged_at': _logged,
        'completed': true,
        'library_exercise_id': 'lib-squat',
      },
    ];
  });
  tearDown(resetFailureSink);

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400; i++) {
      if (ok()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('never: $what');
  }

  /// Starts A's progression read with the first request [match] accepts held.
  Future<({Future<Object?> outcome, Completer<void> gate})> heldAt(
      bool Function(Sent) match) async {
    final gate = server.hold((s) => match(s) && s.who == memberA);
    final outcome = WorkoutService()
        .getExerciseProgression('Squat')
        .then<Object?>((v) => v, onError: (Object e) => e);
    await until(() => server.log.any((s) => match(s) && s.who == memberA),
        'the held read is out');
    return (outcome: outcome, gate: gate);
  }

  int setsReadBy(String who) =>
      server.log.where((s) => _sets(s) && s.who == who).length;

  bool stopRecorded() => reported.any((f) =>
      f.origin == 'WorkoutService.getExerciseProgression' &&
      '${f.error}'.contains('the signed-in account changed'));

  test(
      'THE defect (read 1 -> 2): B signs in while the by-name read is out: '
      'the by-key read is not sent as B, and the stop is recorded', () async {
    final h = await heldAt(_byName);
    await signInAs(memberB);
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise');
    h.gate.complete();
    final outcome = await h.outcome;
    expect(setsReadBy(memberB), 0,
        reason: "THE defect (D6): A's by-key read went out with B's token");
    expect(server.log.where(_byKey), isEmpty);
    expect(outcome, isA<StateError>(),
        reason: "A's figures are not answered to anyone");
    expect(stopRecorded(), isTrue);
  });

  test(
      'THE defect (read 2 -> 3): B signs in while the by-key read is out: '
      'the legacy read is not sent as B', () async {
    final h = await heldAt(_byKey);
    await signInAs(memberB);
    h.gate.complete();
    final outcome = await h.outcome;
    expect(server.log.where((s) => _legacy(s) && s.who == memberB), isEmpty,
        reason: "THE defect (D6): A's legacy read went out with B's token");
    expect(server.log.where(_legacy), isEmpty);
    expect(outcome, isA<StateError>());
    expect(stopRecorded(), isTrue);
  });

  test(
      'THE defect (signed out): A signs out while the by-name read is out: '
      'nothing more is read (not even anonymously)', () async {
    final h = await heldAt(_byName);
    await signOut();
    expect(Supabase.instance.client.auth.currentUser, isNull,
        reason: 'premise');
    h.gate.complete();
    final outcome = await h.outcome;
    expect(server.log.where(_sets), hasLength(1),
        reason: 'only the by-name read A sent before signing out');
    expect(outcome, isA<StateError>());
  });

  test('control: no switch: all three reads go out as A and answer figures',
      () async {
    final h = await heldAt(_byName);
    h.gate.complete();
    final outcome = await h.outcome;
    expect(outcome, isA<List<Map<String, dynamic>>>(), reason: '$outcome');
    expect(server.log.where((s) => _byKey(s) && s.who == memberA),
        hasLength(1));
    expect(server.log.where((s) => _legacy(s) && s.who == memberA),
        hasLength(1));
    expect(setsReadBy(memberB), 0);
    expect(stopRecorded(), isFalse);
    final points = outcome! as List<Map<String, dynamic>>;
    expect(points, hasLength(1));
    expect(points.single['max_weight'], 110.0,
        reason: 'both spellings of the keyed exercise are counted');
  });

  test('control: a token refresh of A (same account) stops nothing', () async {
    final h = await heldAt(_byName);
    await refreshSession();
    h.gate.complete();
    final outcome = await h.outcome;
    expect(outcome, isA<List<Map<String, dynamic>>>(), reason: '$outcome');
    expect(server.log.where((s) => _legacy(s) && s.who == memberA),
        hasLength(1));
    expect(stopRecorded(), isFalse);
  });

  // ── M34 · EC · QA-A #1: the checks inside `_readWithKey` ─────────────────

  test(
      'later page: B signs in while a FULL first page (1000 rows) of the '
      'by-name read is out: no next page is sent as B', () async {
    server.tables['workout_set_logs'] = _fullPage();
    final h = await heldAt(_byName);
    await signInAs(memberB);
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise');
    h.gate.complete();
    final outcome = await h.outcome;
    expect(setsReadBy(memberB), 0,
        reason: "A's next page (offset 1000) went out with B's token");
    expect(server.log.where(_sets), hasLength(1),
        reason: 'only the first page A sent before B signed in');
    expect(outcome, isA<StateError>());
    expect(stopRecorded(), isTrue,
        reason: 'the stop is the account check, not another failure');
  });

  test(
      'fallback (42703, before migration 227): B signs in while the keyed '
      'by-name read is out: the read without the key column is not sent as B',
      () async {
    server.noKeyColumn = true;
    final h = await heldAt((s) => _byName(s) && _keyed(s));
    await signInAs(memberB);
    h.gate.complete();
    final outcome = await h.outcome;
    expect(setsReadBy(memberB), 0,
        reason: "A's read without the key column went out with B's token");
    expect(server.log.where((s) => _byName(s) && !_keyed(s)), isEmpty,
        reason: 'no fallback read at all, as anyone');
    expect(outcome, isA<StateError>());
    expect(stopRecorded(), isTrue);
  });

  test(
      'fallback, later page: 42703, then B signs in while a FULL first page '
      'of the read without the key column is out: no next page is sent as B',
      () async {
    server.noKeyColumn = true;
    server.tables['workout_set_logs'] = _fullPage();
    final h = await heldAt((s) => _byName(s) && !_keyed(s));
    await signInAs(memberB);
    h.gate.complete();
    final outcome = await h.outcome;
    expect(setsReadBy(memberB), 0,
        reason: "A's next fallback page went out with B's token");
    expect(server.log.where((s) => _byName(s) && !_keyed(s)), hasLength(1),
        reason: 'only the fallback first page A sent before B signed in');
    expect(outcome, isA<StateError>());
    expect(stopRecorded(), isTrue);
  });

  test(
      'control: 42703 and no switch: the read is repeated without the key '
      'column as A and answers figures', () async {
    server.noKeyColumn = true;
    // A database without the column has no key on any row.
    server.tables['workout_set_logs'] = [
      {
        'id': 'set-1',
        'user_id': memberA,
        'exercise_name': 'Squat',
        'weight_kg': 100,
        'reps': 5,
        'logged_at': _logged,
        'completed': true,
      },
    ];
    final h = await heldAt((s) => _byName(s) && _keyed(s));
    h.gate.complete();
    final outcome = await h.outcome;
    expect(outcome, isA<List<Map<String, dynamic>>>(), reason: '$outcome');
    expect(
        server.log.where(
            (s) => _byName(s) && !_keyed(s) && s.who == memberA),
        hasLength(1),
        reason: 'premise: the 42703 answer takes the fallback path');
    expect(setsReadBy(memberB), 0);
    expect(stopRecorded(), isFalse);
    final points = outcome! as List<Map<String, dynamic>>;
    expect(points.single['max_weight'], 100.0);
  });
}
