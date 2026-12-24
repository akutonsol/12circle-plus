import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · S1-R1 (REVIEW_S1): `deleteExercise` called with nobody
// signed in skipped the voice-note lookup and sent the DELETE at once, with
// the publishable (anon) key. RLS (005) matches no row, so nothing was lost,
// but a delete went out for nobody (P0-FL-59d).
//
// The fix is the null arm every sibling in this file already has
// (upsertCoachOverlay 849, createCoachingPack 903, uploadCoachVoice 971,
// setCoachVoice 1056, clearCoachVoice 1198): nothing is sent, the method's
// own existing words ("No exercise was deleted", already its 0-row answer)
// are left in lastError and recorded once, and it answers false.
//
// MOCKED: support/coach_tools_server.dart (the real auth client; every
// request logged with the account its bearer token names).
// HOW TO SEE IT FAIL: custom_exercise_service.dart from cplus-run/mission25/
// impl/S2/before/ (logs/S1-R1_before.log).

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];
  late CustomExerciseService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    // RLS "coaches manage own exercises": nobody but A matches A's row.
    server.zeroRows = (s) => s.who != memberA;
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService()..lastError = 'stale';
  });
  tearDown(resetFailureSink);

  test('signed out at the start: nothing is sent; false; recorded once',
      () async {
    await signOut();
    expect(await svc.deleteExercise('ex-1'), isFalse);
    expect(server.log, isEmpty,
        reason: 'S1-R1: the DELETE went out with the anon key');
    expect(reported.map((f) => f.origin),
        ['CustomExerciseService.deleteExercise']);
    expect(reported.single.error, 'No exercise was deleted');
    expect(svc.lastError, 'No exercise was deleted');
  });

  test('control: signed in as A -> the lookup and the DELETE go out as A',
      () async {
    await signInAs(memberA);
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.log.map((s) => '${s.method} ${s.table} ${s.who}'), [
      'GET coach_exercise_media $memberA',
      'DELETE custom_exercises $memberA',
    ]);
    expect(reported, isEmpty);
    expect(svc.lastError, isNull);
  });
}
