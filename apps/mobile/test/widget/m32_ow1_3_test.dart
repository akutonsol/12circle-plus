import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/exercise_database_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-1 · #3 (team/sweep_sec.out finding 3): Exercise detail,
// admin "Enrich with AI" on an exercise with no slug.
//
// The screen first writes a slug (`updateExercise`), then invokes
// `enrich-exercise`. Its `owner` was taken but used only for the library
// refresh: after the slug write landed nothing asked who is signed in. Admin A
// taps Enrich; while the slug write is out B signs in; until the next frame
// A's page is still mounted. The enrichment then went out with B's token
// (an admin B rewrites A's exercise content and is billed for the call), the
// page re-read the exercise as B and drew into A's old tree. Now `stoppedFor`
// is asked after the slug write (the B1-F9 pattern): nothing more is sent as
// B, the stop is recorded, nothing is drawn or said.
//
// Fix round 1 (team/ow1_sec_r1.out F1, team/ow1_qa_r2.out 1 and 6): the same
// switch while the ENRICHMENT is out (the guard after `enrichWithAI`), while
// the READ-BACK (`getExerciseBySlug`) is out, and while a slug write that
// FAILS is out. "Nothing said" is checked before any frame: the messenger the
// SnackBar would go through is not marked for a rebuild (each control shows
// it is, on the same path, without a switch), so the check does not depend on
// the next account's tree replacing the old one.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are admins; the page's exercise comes from selectedExerciseDetailProvider
// on every generation; path_provider never answers. No frame is drawn between
// the switch and the answer (switchNoFrame / settleNoFrame).
// HOW TO SEE IT FAIL: exercise_detail_screen.dart at 39be922 (logs
// eng_ow1_before.*); the fix-round tests by removing the one `stoppedFor`
// each names (logs eng_ow1f_*).

const _exId = 'e0e00000-0000-4000-8000-000000000003';
const _slug = 'goblet-squat';

bool _enrich(Sent s) => s.table == 'enrich-exercise';
bool _slugWrite(Sent s) => s.query.contains('id=eq.$_exId');
bool _reread(Sent s) =>
    s.method == 'GET' &&
    s.table == 'custom_exercises' &&
    s.query.contains('slug=eq.');
bool _slugRead(Sent s) => _reread(s) && s.query.contains('slug=eq.$_slug');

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
      for (final u in [memberA, memberB]) {'id': u, 'role': 'admin'},
    ];
  });
  tearDown(resetFailureSink);

  final pages = {'detail': () => const ExerciseDetailScreen()};
  final overrides = [
    selectedExerciseDetailProvider.overrideWith((ref) =>
        ExerciseDetail.fromJson({'id': _exId, 'name': 'Goblet Squat'})),
  ];
  final sluggedOverrides = [
    selectedExerciseDetailProvider.overrideWith((ref) => ExerciseDetail.fromJson(
        {'id': _exId, 'name': 'Goblet Squat', 'slug': _slug})),
  ];

  /// The messenger the page's SnackBar would go through: marked for a rebuild
  /// the moment anything is shown, before a frame draws it.
  Element messenger(WidgetTester t) => t.element(find
      .ancestor(
          of: find.byType(ExerciseDetailScreen),
          matching: find.byType(ScaffoldMessenger))
      .first);

  /// The page's selected exercise, read from its own (A's) container.
  ExerciseDetail? selected(WidgetTester t) => ProviderScope.containerOf(
          t.element(find.byType(ExerciseDetailScreen)),
          listen: false)
      .read(selectedExerciseDetailProvider);

  /// A taps "Enrich with AI" on the slug-less exercise; the slug write is held.
  Future<HeldWrite> startEnrich(WidgetTester t) async {
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'detail');
    await pumpUntil(t, () => find.text('Enrich with AI').evaluate().isNotEmpty,
        what: 'the admin enrich button');
    final w = holdA(server, 'PATCH', 'custom_exercises', where: _slugWrite);
    await t.tap(find.text('Enrich with AI'));
    await pumpUntil(t, () => w.out, what: 'the slug write is out');
    expect(server.log.where(_enrich), isEmpty, reason: 'premise');
    return w;
  }

  /// A taps "Enrich with AI" on an exercise that has a slug; [hold] is held.
  Future<HeldWrite> startSlugged(
      WidgetTester t, HeldWrite Function() hold) async {
    server.tables['custom_exercises'] = [
      {'id': _exId, 'name': 'Goblet Squat', 'slug': _slug, 'coach_id': memberA},
    ];
    await mountLanded(t, pages, overrides: sluggedOverrides);
    await openPage(t, 'detail');
    await pumpUntil(t, () => find.text('Enrich with AI').evaluate().isNotEmpty,
        what: 'the admin enrich button');
    final w = hold();
    await t.tap(find.text('Enrich with AI'));
    await pumpUntil(t, () => w.out, what: 'the held request is out');
    expect(server.log.where((s) => s.method == 'PATCH'), isEmpty,
        reason: 'premise: no slug write for an exercise that has one');
    return w;
  }

  /// Lets [w] answer with real time and NO frame; waits until it is answered.
  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the held request was answered');
    await settleNoFrame(t, rounds: 20);
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'ExerciseDetailScreen._enrich' &&
      '${f.error}'.contains('the signed-in account changed'));

  /// A's page is still mounted, B is signed in, nothing said yet.
  void switchedPremise(WidgetTester t) {
    expect(find.text('Goblet Squat'), findsWidgets,
        reason: "premise: A's detail page is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
    expect(messenger(t).dirty, isFalse, reason: 'premise: nothing said yet');
  }

  testWidgets(
      'THE defect: B signs in while the slug write is out, the old tree is '
      'still mounted when it lands: enrich-exercise is not invoked as B (or '
      'anyone), nothing is read, drawn or said, the stop is recorded',
      (t) async {
    final w = await startEnrich(t);
    await switchNoFrame(t, memberB);
    switchedPremise(t);
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _enrich(s) && s.who == memberB), isEmpty,
        reason: "THE defect: enrich-exercise went out with B's token");
    expect(server.log.where(_enrich), isEmpty, reason: 'nor as anyone else');
    expect(server.log.where(_reread), isEmpty,
        reason: 'nor is the exercise re-read, as B or anyone');
    expect(stoppedRecorded(), isTrue,
        reason: 'the stop is recorded, as stoppedFor does elsewhere');
    expect(messenger(t).dirty, isFalse,
        reason: 'nothing is said into the old tree (before any frame)');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, no frame either: enrich-exercise is invoked as A '
      'once, the exercise re-read as A, and A is told (so the zero above is '
      'the owner check)', (t) async {
    final w = await startEnrich(t);
    expect(messenger(t).dirty, isFalse, reason: 'premise: nothing said yet');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _enrich(s) && s.who == memberA).length, 1,
        reason: 'its own enrichment, without a frame');
    expect(server.readsBy(memberA, _reread), 1);
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expect(stoppedRecorded(), isFalse);
    expect(messenger(t).dirty, isTrue,
        reason: 'A is told before any frame (the measure above can see it)');
    await settleReal(t);
    expect(find.text('Coaching content generated ✨'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      'fix r1 (QA 1): B signs in while enrich-exercise is out: the exercise is '
      'not re-read (as B or anyone), nothing is said or replaced, the stop is '
      'recorded', (t) async {
    final w = await startSlugged(
        t, () => holdA(server, 'POST', 'enrich-exercise'));
    await switchNoFrame(t, memberB);
    switchedPremise(t);
    final before = selected(t);
    await releaseNoFrame(t, w);
    expect(server.log.where(_enrich).length, 1,
        reason: 'premise: only the enrichment A sent');
    expect(server.readsBy(memberB, _slugRead), 0,
        reason: "THE defect: the exercise was re-read with B's token");
    expect(server.log.where(_slugRead), isEmpty, reason: 'nor as anyone');
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    expect(messenger(t).dirty, isFalse,
        reason: 'nothing is said into the old tree (before any frame)');
    expect(identical(selected(t), before), isTrue,
        reason: "A's page's selected exercise is not replaced");
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'fix r1 (security F1): B signs in while the read-back is out: nothing of '
      'it is drawn, said or opened in the old tree, the stop is recorded',
      (t) async {
    final w = await startSlugged(t,
        () => holdA(server, 'GET', 'custom_exercises', where: _slugRead));
    expect(server.log.where((s) => _enrich(s) && s.who == memberA).length, 1,
        reason: 'premise: the enrichment went out as A first');
    await switchNoFrame(t, memberB);
    switchedPremise(t);
    final before = selected(t);
    await releaseNoFrame(t, w);
    expect(messenger(t).dirty, isFalse,
        reason: 'THE defect: "Coaching content generated" was said into the '
            'old tree (checked before any frame)');
    expect(identical(selected(t), before), isTrue,
        reason: "THE defect: the read-back replaced A's page's exercise");
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    expect(server.log.where(_slugRead).length, 1,
        reason: 'only the read A sent');
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (slugged): no switch, no frame: enrich-exercise and the '
      'read-back go out as A once each, the exercise is replaced and A is told',
      (t) async {
    final w = await startSlugged(
        t, () => holdA(server, 'POST', 'enrich-exercise'));
    expect(messenger(t).dirty, isFalse, reason: 'premise: nothing said yet');
    final before = selected(t);
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _enrich(s) && s.who == memberA).length, 1);
    expect(server.readsBy(memberA, _slugRead), 1);
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expect(stoppedRecorded(), isFalse);
    expect(messenger(t).dirty, isTrue, reason: 'A is told, before any frame');
    expect(identical(selected(t), before), isFalse,
        reason: 'the read-back replaces the selected exercise');
    await settleReal(t);
    expect(find.text('Coaching content generated ✨'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      'fix r1 (QA 6): B signs in while the slug write is out and it FAILS: '
      "A's failure is not said into the old tree, nothing more is sent, the "
      'stop is recorded', (t) async {
    server.failing = _slugWrite;
    final w = await startEnrich(t);
    await switchNoFrame(t, memberB);
    switchedPremise(t);
    await releaseNoFrame(t, w);
    expect(messenger(t).dirty, isFalse,
        reason: "THE defect: \"Couldn't prepare this exercise\" was said into "
            'the old tree (checked before any frame)');
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    expect(server.log.where(_enrich), isEmpty);
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (failed slug write): no switch, no frame: A is told before any '
      'frame, and nothing more is sent', (t) async {
    server.failing = _slugWrite;
    final w = await startEnrich(t);
    expect(messenger(t).dirty, isFalse, reason: 'premise: nothing said yet');
    await releaseNoFrame(t, w);
    expect(stoppedRecorded(), isFalse);
    expect(messenger(t).dirty, isTrue, reason: 'A is told, before any frame');
    expect(server.log.where(_enrich), isEmpty);
    await settleReal(t);
    expect(find.textContaining('prepare this exercise for AI enrichment'),
        findsOneWidget);
    await unmountLanded(t);
  });

  // ── Mission 33 · PK-7 (survey D12; team/ow1_qa_r3.out note 7) ─────────
  // The guard after `enrichWithAI` was tested on the success path only. When
  // the enrichment FAILS while another account signs in, the same guard must
  // keep "Couldn't generate coaching content" out of the old tree.
  // HOW TO SEE IT FAIL: the PK-7 mutant that moves that guard below the
  // `!res.ok` branch (lead runs it).

  testWidgets(
      'PK-7 (failed enrichment): B signs in while enrich-exercise is out and '
      "it FAILS: A's failure is not said into the old tree, nothing is read, "
      'the stop is recorded', (t) async {
    server.failing = _enrich; // decided when the request arrives
    final w = await startSlugged(
        t, () => holdA(server, 'POST', 'enrich-exercise'));
    await switchNoFrame(t, memberB);
    switchedPremise(t);
    final before = selected(t);
    await releaseNoFrame(t, w);
    expect(server.log.where(_enrich), hasLength(1),
        reason: 'premise: only the enrichment A sent');
    expect(messenger(t).dirty, isFalse,
        reason: "THE gap: \"Couldn't generate coaching content\" was said "
            'into the old tree (checked before any frame)');
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    expect(server.log.where(_slugRead), isEmpty, reason: 'nothing read back');
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expect(identical(selected(t), before), isTrue);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 control (failed enrichment): no switch, no frame: A is told before '
      'any frame, and nothing is read back', (t) async {
    server.failing = _enrich;
    final w = await startSlugged(
        t, () => holdA(server, 'POST', 'enrich-exercise'));
    expect(messenger(t).dirty, isFalse, reason: 'premise: nothing said yet');
    await releaseNoFrame(t, w);
    expect(stoppedRecorded(), isFalse);
    expect(messenger(t).dirty, isTrue, reason: 'A is told, before any frame');
    expect(server.log.where(_slugRead), isEmpty);
    await settleReal(t);
    expect(find.textContaining('generate coaching content'), findsOneWidget);
    await unmountLanded(t);
  });
}
