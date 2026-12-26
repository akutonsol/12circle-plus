import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/exercise_database_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_database_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-1 · #2 (team/sweep_sec.out finding 2): Exercise Database's
// bulk video enrichment loop had no owner or `mounted` check.
//
// Coach A taps the staff video button; the loop invokes
// `enrich-exercise-videos` once per 40 names. While the first batch is out B
// signs in. Every later batch went out with B's token (the function writes the
// global exercise_videos cache with the service role and spends API quota,
// attributed to B), `setState` ran on A's old tree and the run's SnackBar was
// shown through A's captured messenger. Now the loop runs only while the
// screen is mounted and its owner signed in (as the content center's
// `_enrichAll`), and `stoppedFor` is asked before anything is said.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are coaches; the two library lists are empty on every generation;
// path_provider never answers (the library cards' image cache waits, as in
// m24_i3_ex_yt_video_enrichment_recorded_test). No frame is drawn between the
// switch and the answer (switchNoFrame / settleNoFrame).
// HOW TO SEE IT FAIL: exercise_database_screen.dart at 39be922 (logs
// eng_ow1_before.*).

bool _enrich(Sent s) => s.table == 'enrich-exercise-videos';

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
    server.answers['enrich-exercise-videos'] = {'updated': 3};
  });
  tearDown(resetFailureSink);

  final pages = {'db': () => const ExerciseDatabaseScreen()};
  final overrides = [
    myExercisesProvider.overrideWith((ref) async => const <ExerciseDetail>[]),
    globalApprovedExercisesProvider
        .overrideWith((ref) async => const <ExerciseDetail>[]),
  ];

  /// A taps the video button; the first batch is held.
  Future<HeldWrite> startRun(WidgetTester t) async {
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'db');
    await pumpUntil(t,
        () => find.byIcon(Icons.video_library_outlined).evaluate().isNotEmpty,
        what: 'the staff video button');
    final w = holdA(server, 'POST', 'enrich-exercise-videos');
    await t.tap(find.byIcon(Icons.video_library_outlined));
    await pumpUntil(t, () => w.out, what: 'the first batch is out');
    expect(server.log.where(_enrich).length, 1, reason: 'premise');
    return w;
  }

  /// Lets [w] answer with real time and NO frame; waits until it is answered.
  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the batch was answered');
    await settleNoFrame(t, rounds: 20);
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'ExerciseDatabaseScreen._runVideoEnrichment' &&
      '${f.error}'.contains('the signed-in account changed'));

  testWidgets(
      'THE defect: B signs in while the first batch is out, the old tree is '
      'still mounted when it lands: no later batch goes out as B, nothing is '
      'drawn or said, the stop is recorded', (t) async {
    final w = await startRun(t);
    await switchNoFrame(t, memberB);
    final screen = t.element(find.byType(ExerciseDatabaseScreen));
    expect(find.text('Exercise Database'), findsOneWidget,
        reason: "premise: A's screen is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
    expect(screen.dirty, isFalse, reason: 'premise: nothing to draw yet');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _enrich(s) && s.who == memberB), isEmpty,
        reason: "THE defect: the next batches went out with B's token");
    expect(server.log.where(_enrich).length, 1,
        reason: 'only the batch A started');
    expect(stoppedRecorded(), isTrue,
        reason: 'the stop is recorded, as stoppedFor does elsewhere');
    expect(screen.dirty, isFalse,
        reason: "nothing is drawn into A's old tree");
    await settleReal(t);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'nothing is said for an account that left');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch: every batch goes out as A and A is told (so the '
      'zero above is the owner check)', (t) async {
    final w = await startRun(t);
    w.gate.complete();
    await pumpUntil(t, () => find.byType(SnackBar).evaluate().isNotEmpty,
        what: 'the run SnackBar');
    // The screen's own name list: the built-in library's distinct names.
    final names = {
      for (final e in ExerciseDatabaseService().getAllExercises()) e.name,
    }.where((n) => n.trim().isNotEmpty).length;
    final batches = (names + 39) ~/ 40;
    expect(batches, greaterThanOrEqualTo(2),
        reason: 'premise: the library is more than one batch of 40');
    expect(server.log.where((s) => _enrich(s) && s.who == memberA).length,
        batches,
        reason: 'exactly one call per batch of 40 names');
    expect(server.log.where((s) => _enrich(s) && s.who == memberB), isEmpty);
    expect(stoppedRecorded(), isFalse);
    // Shown by the app's one messenger in each Scaffold (base page and screen).
    expect(find.textContaining('Video enrichment done'), findsWidgets);
    await unmountLanded(t);
  });
}
