import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S3 · REVIEW_S2 F2: `createProgram` read the signed-in coach and
// sent the INSERT whoever (or nobody) that was. With nobody signed in at the
// start, the programme went out with the anon key and `coach_id: null`, for
// RLS to refuse: "for nobody, something is sent" (S1-R1's class).
// `createEngineProgram` reaches it in the same synchronous turn, so it sent
// the same INSERT.
//
// The fix is the file's own null-at-start arm, as `assignHabits` (refuse
// rather than send: a StateError for the caller, who records it). Nothing is
// sent. `createEngineProgram` keeps its existing failure outcome: the error
// in `lastError`, recorded once under its own origin, null.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names). The fake
// does not model RLS: before the fix the anon INSERT is answered with a row.
// HOW TO SEE IT FAIL: coach_program_service.dart from cplus-run/mission25/
// impl/S3/before/ (logs/F2_before.log).

bool _insert(Sent s) => s.table == 'workout_programs' && s.method == 'POST';

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];
  late CoachProgramService svc;
  const strategy = {'program_type': 'Strength', 'duration_weeks': 8};
  const plan = {'duration_weeks': 8};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = CoachProgramService()..lastError = 'stale';
  });
  tearDown(resetFailureSink);

  final notSignedIn = isA<StateError>()
      .having((e) => e.message, 'message', contains('Not signed in'));

  test('control: as A, createProgram sends the INSERT as A, stamped A',
      () async {
    final row = await svc.createProgram({'name': 'Plan'});
    expect(row['id'], 'row-1');
    expect(server.log.where(_insert).map((s) => s.who), [memberA]);
    expect(server.log.where(_insert).single.json['coach_id'], memberA);
    expect(reported, isEmpty);
  });

  test('control: as A, createEngineProgram saves and returns the id', () async {
    expect(await svc.createEngineProgram(strategy, plan), 'row-1');
    expect(server.log.where(_insert).map((s) => s.who), [memberA]);
    expect(svc.lastError, isNull);
    expect(reported, isEmpty);
  });

  test(
      'signed out at the start: createProgram sends nothing and refuses '
      '(a StateError for the caller)', () async {
    await signOut();
    await expectLater(svc.createProgram({'name': 'Plan'}), throwsA(notSignedIn),
        reason: 'F2: the INSERT went out as anon with coach_id null');
    expect(server.log, isEmpty, reason: 'nothing is sent for nobody');
    expect(reported, isEmpty, reason: 'the caller records it, as assignHabits');
  });

  test(
      'signed out at the start: createEngineProgram sends nothing; null, '
      'lastError set and recorded once under its own origin', () async {
    await signOut();
    expect(await svc.createEngineProgram(strategy, plan), isNull);
    expect(server.log, isEmpty,
        reason: 'F2: the INSERT went out as anon with coach_id null');
    expect(svc.lastError, notSignedIn);
    expect(reported.map((f) => f.origin),
        ['CoachProgramService.createEngineProgram']);
    expect(identical(reported.single.error, svc.lastError), isTrue);
  });
}
