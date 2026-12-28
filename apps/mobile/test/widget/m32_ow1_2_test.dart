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

  // ── Mission 33 · PK-7 (survey D12; team/ow1_qa_r2.out note 3) ─────────
  // Three paths of the loop's `mounted && stillSignedIn(owner)` check
  // (exercise_database_screen.dart:82) had no test: a switch during a LATER
  // batch, Back with no switch, and a plain sign-out. (What Back then says is
  // UX F1 / Security F6, an owner decision: not asserted here.)
  // HOW TO SEE IT FAIL: the PK-7 mutants (lead runs them).

  int libraryBatches() {
    final names = {
      for (final e in ExerciseDatabaseService().getAllExercises()) e.name,
    }.where((n) => n.trim().isNotEmpty).length;
    return (names + 39) ~/ 40;
  }

  /// Holds A's [n]th video batch (1-based), and only that one.
  HeldWrite holdBatch(int n) {
    Sent? nth;
    return HeldWrite(server, (s) {
      if (nth == null && _enrich(s) && s.who == memberA) {
        final mine = server.log.where((x) => _enrich(x) && x.who == memberA);
        if (mine.length == n && identical(mine.last, s)) nth = s;
      }
      return identical(s, nth);
    });
  }

  // The built-in library is two batches of 40 today, so the LATER batch is
  // also the last: this pins the guards after it (nothing drawn, nothing
  // said, the stop recorded), on a run where a batch had already landed for
  // A. Should the library grow, the hold below still takes the last batch.
  testWidgets(
      'PK-7 (later batch): B signs in while the LAST batch is out (an earlier '
      'one landed for A), the old tree still mounted: nothing more goes out '
      '(as B or anyone), nothing is drawn or said, the stop is recorded',
      (t) async {
    final batches = libraryBatches();
    expect(batches, greaterThanOrEqualTo(2),
        reason: 'premise: a batch after the first exists');
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'db');
    await pumpUntil(t,
        () => find.byIcon(Icons.video_library_outlined).evaluate().isNotEmpty,
        what: 'the staff video button');
    final w = holdBatch(batches);
    await t.tap(find.byIcon(Icons.video_library_outlined));
    await pumpUntil(t, () => w.out, what: 'the last batch is out');
    await t.pump(); // drawn while A is signed in
    expect(server.log.where(_enrich), hasLength(batches), reason: 'premise');
    expect(server.answered.where(_enrich), hasLength(batches - 1),
        reason: 'premise: the earlier batches landed for A');
    final screen = t.element(find.byType(ExerciseDatabaseScreen));
    expect(screen.dirty, isFalse, reason: 'premise: drawn');
    await switchNoFrame(t, memberB);
    expect(screen.dirty, isFalse, reason: 'premise: nothing to draw yet');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _enrich(s) && s.who == memberB), isEmpty,
        reason: "THE gap: a later batch went out with B's token");
    expect(server.log.where(_enrich), hasLength(batches),
        reason: 'only the batches A started');
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    expect(screen.dirty, isFalse, reason: "nothing is drawn into A's old tree");
    await settleReal(t);
    expect(find.byType(SnackBar), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 (Back, no switch): A leaves the screen while the first batch is '
      'out: no further batch goes out once it lands', (t) async {
    expect(libraryBatches(), greaterThanOrEqualTo(2), reason: 'premise');
    final w = await startRun(t);
    // Back (the screen's own top bar has a custom back control): its route
    // is popped and leaves at the end of its transition.
    t
        .state<NavigatorState>(find
            .ancestor(
                of: find.byType(ExerciseDatabaseScreen),
                matching: find.byType(Navigator))
            .first)
        .pop();
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('BASE'), findsOneWidget, reason: 'premise: back at BASE');
    expect(find.byType(ExerciseDatabaseScreen), findsNothing,
        reason: 'premise: the screen is gone');
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleReal(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the batch was answered');
    await settleReal(t, rounds: 12);
    expect(server.log.where(_enrich), hasLength(1),
        reason: 'THE gap: the loop went on for a screen that was closed');
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expect(stoppedRecorded(), isFalse, reason: 'A is still signed in');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 (sign-out): A signs out while the first batch is out, nobody signs '
      'in: no further batch goes out (as anyone), nothing is drawn, the stop '
      'is recorded', (t) async {
    final w = await startRun(t);
    await t.pump(); // drawn while A is signed in
    final screen = t.element(find.byType(ExerciseDatabaseScreen));
    await switchNoFrame(t, null);
    expect(Supabase.instance.client.auth.currentUser, isNull,
        reason: 'premise: signed out');
    expect(screen.dirty, isFalse, reason: 'premise: nothing to draw yet');
    await releaseNoFrame(t, w);
    expect(server.log.where(_enrich), hasLength(1),
        reason: 'THE gap: a sign-out is an account change too; the next '
            'batch went out with no account');
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    expect(screen.dirty, isFalse, reason: "nothing is drawn into A's old tree");
    await settleReal(t);
    expect(find.byType(SnackBar), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });
}
