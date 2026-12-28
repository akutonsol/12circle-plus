import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-2 · sweep_sec finding #6: Continuous Coaching "Evaluate
// week" checked only `_firstLoad.isCurrent(session)` after the
// `weekly_feedback` upsert. That check lags the auth client until the screen
// rebuilds, so when coach B signed in while A's upsert was out and the
// answer landed before the next frame, `evaluate_week` went out with B's
// token for A's program, into A's tree, which is never drawn again. Now the
// screen asks `stoppedFor(owner, …)` after the upsert, as M27R B1-F9 does:
// nothing more is sent for an account that is no longer signed in, and that
// is recorded.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are coaches. No frame is drawn between the switch and the answer
// (switchNoFrame / settleNoFrame), so the old tree is still mounted.
// HOW TO SEE IT FAIL: continuous_coaching_screen.dart at 58e9fac
// (logs eng_ow2_6_before.*).
//
// OW-2 fix round 1 (UX finding 2): the stop returned before `_busy` was
// cleared. Under the real AccountScope A -> B -> A remounts the screen on the
// next frame, so the flag dies with it; with no AccountScope (and no frame
// while B is in) the same State is kept for A, and Evaluate week stayed busy
// for good. The A -> B -> A test mounts the app WITHOUT AccountScope for that
// reason. HOW TO SEE IT FAIL: drop the `_busy = false` in the stop branch
// (logs eng_ow2r1_*_before).

/// The landed app with no AccountScope: nothing is remounted on a switch.
Future<void> mountBare(WidgetTester t, Map<String, Widget Function()> pages) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1200, 4000);
  addTearDown(t.view.reset);
  await t.runAsync(() => signInAs(memberA));
  await t.pumpWidget(ProviderScope(child: LandedApp(pages: pages)));
  await settleReal(t);
  expect(find.text('BASE'), findsOneWidget, reason: 'premise');
}

bool _evaluateWeek(Sent s) => s.table == 'evaluate_week';

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
    server.tables['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': memberA},
    ];
    server.answers['evaluate_week'] = {
      'action': 'REDUCE_VOLUME',
      'reason': 'Recovery is low',
      'needs_approval': false,
      'coaching_mode': 'auto',
      'affected_weeks': [2, 8],
      'rules_triggered': ['R-recovery'],
    };
  });
  tearDown(resetFailureSink);

  final pages = {'cc': () => const ContinuousCoachingScreen()};

  Future<HeldWrite> startEvaluate(WidgetTester t, {bool bare = false}) async {
    await (bare ? mountBare(t, pages) : mountLanded(t, pages));
    await openPage(t, 'cc');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: 'the program list');
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    final w = holdA(server, 'POST', 'weekly_feedback');
    await t.tap(find.text('Evaluate week'));
    await pumpUntil(t, () => w.out, what: 'the feedback save is out');
    return w;
  }

  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the save was answered');
    await settleNoFrame(t, rounds: 12);
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'ContinuousCoaching._evaluate' &&
      '${f.error}'.contains('the signed-in account changed'));

  testWidgets(
      'THE defect: B signs in while the feedback save is out, the old tree is '
      'still mounted when it lands: evaluate_week is not sent as B (or as '
      'anyone), and the stop is recorded', (t) async {
    final w = await startEvaluate(t);
    await switchNoFrame(t, memberB);
    expect(find.text('Continuous Coaching'), findsOneWidget,
        reason: "premise: A's screen is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _evaluateWeek(s) && s.who == memberB),
        isEmpty,
        reason: "THE defect (#6): A's screen sent evaluate_week with B's "
            'token after the save landed');
    expect(server.log.where(_evaluateWeek), isEmpty,
        reason: 'nothing as A either: A is not signed in');
    expect(stoppedRecorded(), isTrue,
        reason: 'the stop is recorded, as stoppedFor does elsewhere');
    await settleReal(t);
    expect(find.text('Recovery is low'), findsNothing,
        reason: 'nothing of A is drawn in B\'s tree');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'A -> B -> A, no frame while B is in, no AccountScope (the same State '
      'kept): Evaluate week is not left busy for A, and it evaluates as A',
      (t) async {
    final w = await startEvaluate(t, bare: true);
    final screen = t.state(find.byType(ContinuousCoachingScreen));
    await switchNoFrame(t, memberB);
    await releaseNoFrame(t, w);
    expect(stoppedRecorded(), isTrue, reason: 'premise: stopped while B was in');
    expect(server.log.where(_evaluateWeek), isEmpty, reason: 'premise');
    await switchNoFrame(t, memberA);
    await settleReal(t);
    expect(identical(t.state(find.byType(ContinuousCoachingScreen)), screen),
        isTrue, reason: 'premise: the same State, not a new screen');
    expect(find.text('Evaluate week'), findsOneWidget,
        reason: 'UX finding 2: the stop left Evaluate week busy for good');
    await t.tap(find.text('Evaluate week'));
    await settleReal(t, rounds: 12);
    expect(server.log.where((s) => _evaluateWeek(s) && s.who == memberA),
        hasLength(1), reason: "A's own evaluation, once A is back");
    expect(server.log.where((s) => _evaluateWeek(s) && s.who == memberB),
        isEmpty);
    expect(find.textContaining('Recovery is low'), findsWidgets);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── OW-2 fix round 2 ────────────────────────────────────────────────
  // Security F2 / note 5: after `evaluate_week` and after
  // `regenerate_program` only `mounted && isCurrent` was checked, and
  // `isCurrent` lags the auth client: A's answer was set into the tree B is
  // on. Checked BEFORE any frame: the screen's element is still clean (an
  // account switch alone does not dirty it — the gate's watch flushes on the
  // next frame — so a dirty element here is the result's setState).
  // HOW TO SEE IT FAIL: comment out the matching `stoppedFor` after the
  // second request (logs eng_ow2r2_before_*).

  bool stoppedWith(String origin, String what) => reported.any((f) =>
      f.origin == origin &&
      '${f.error}'.contains(what) &&
      '${f.error}'.contains('the signed-in account changed'));

  testWidgets(
      'fix round 2 (security F2): B signs in while evaluate_week is out: A\'s '
      'evaluation is not set into the old tree (clean before any frame), and '
      'the stop is recorded', (t) async {
    await mountLanded(t, pages);
    await openPage(t, 'cc');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: 'the program list');
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    final e = holdA(server, 'POST', 'evaluate_week');
    await t.tap(find.text('Evaluate week'));
    await pumpUntil(t, () => e.out, what: 'evaluate_week is out');
    await t.pump(); // anything set so far drawn, A still signed in
    final screen = t.element(find.byType(ContinuousCoachingScreen));
    await switchNoFrame(t, memberB);
    expect(screen.dirty, isFalse, reason: 'premise: a switch alone does not '
        'dirty the screen before a frame');
    await releaseNoFrame(t, e);
    expect(screen.dirty, isFalse,
        reason: "security F2: A's evaluation was set (setState) into the "
            'tree B is on');
    expect(stoppedWith('ContinuousCoaching._evaluate', 'show the evaluation'),
        isTrue, reason: 'the stop is recorded');
    expect(server.log.where((s) => _evaluateWeek(s) && s.who == memberB),
        isEmpty);
    await settleReal(t);
    expect(find.text('Recovery is low'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'fix round 2 (security note 5): B signs in while regenerate_program is '
      "out: A's regeneration is not set into the old tree (clean before any "
      'frame), and the stop is recorded', (t) async {
    server.answers['regenerate_program'] = {
      'status': 'applied',
      'version': 2,
      'diff': <Object>[],
    };
    final w = await startEvaluate(t);
    await releaseNoFrame(t, w);
    await settleReal(t);
    await pumpUntil(t, () => find.text('Apply').evaluate().isNotEmpty,
        what: 'the Apply button');
    final r = holdA(server, 'POST', 'regenerate_program');
    await t.tap(find.text('Apply'));
    await pumpUntil(t, () => r.out, what: 'regenerate_program is out');
    await t.pump(); // the tap's own setState drawn, A still signed in
    final screen = t.element(find.byType(ContinuousCoachingScreen));
    await switchNoFrame(t, memberB);
    expect(screen.dirty, isFalse, reason: 'premise: a switch alone does not '
        'dirty the screen before a frame');
    await releaseNoFrame(t, r);
    expect(screen.dirty, isFalse,
        reason: "security note 5: A's regeneration was set (setState) into "
            'the tree B is on');
    expect(stoppedWith('ContinuousCoaching._apply', 'show the regeneration'),
        isTrue, reason: 'the stop is recorded');
    await settleReal(t);
    expect(find.textContaining('future weeks regenerated'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (fix round 2): no switch, no frame: the regeneration is set '
      '(the element is dirty before the frame) and shown', (t) async {
    server.answers['regenerate_program'] = {
      'status': 'applied',
      'version': 2,
      'diff': <Object>[],
    };
    final w = await startEvaluate(t);
    await releaseNoFrame(t, w);
    await settleReal(t);
    await pumpUntil(t, () => find.text('Apply').evaluate().isNotEmpty,
        what: 'the Apply button');
    final r = holdA(server, 'POST', 'regenerate_program');
    await t.tap(find.text('Apply'));
    await pumpUntil(t, () => r.out, what: 'regenerate_program is out');
    await t.pump(); // the tap's own setState drawn
    final screen = t.element(find.byType(ContinuousCoachingScreen));
    expect(screen.dirty, isFalse, reason: 'premise');
    await releaseNoFrame(t, r);
    expect(screen.dirty, isTrue,
        reason: 'the probe sees a real setState before any frame');
    await settleReal(t);
    expect(find.textContaining('future weeks regenerated (v2)'), findsOneWidget);
    await unmountLanded(t);
  });

  // Mission 33 · PK-7 (survey D13; team/ow2_qa_r4.out note 1): the "security
  // F2" test had no control of its own showing that, with no switch, the
  // evaluation's setState is seen by the same pre-frame probe.
  testWidgets(
      'PK-7 control (security F2): no switch, no frame: the evaluation is set '
      '(the element is dirty before the frame) and shown', (t) async {
    await mountLanded(t, pages);
    await openPage(t, 'cc');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: 'the program list');
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    final e = holdA(server, 'POST', 'evaluate_week');
    await t.tap(find.text('Evaluate week'));
    await pumpUntil(t, () => e.out, what: 'evaluate_week is out');
    await t.pump(); // anything set so far drawn
    final screen = t.element(find.byType(ContinuousCoachingScreen));
    expect(screen.dirty, isFalse, reason: 'premise');
    await releaseNoFrame(t, e);
    expect(screen.dirty, isTrue,
        reason: 'the probe sees the evaluation\'s setState before any frame');
    expect(stoppedWith('ContinuousCoaching._evaluate', 'show the evaluation'),
        isFalse);
    await settleReal(t);
    expect(find.textContaining('Recovery is low'), findsWidgets);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, no frame either: evaluate_week goes out as A once '
      'when the save lands, and the evaluation is shown', (t) async {
    final w = await startEvaluate(t);
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _evaluateWeek(s) && s.who == memberA),
        hasLength(1),
        reason: 'its own evaluation, sent without a frame');
    expect(server.log.where((s) => _evaluateWeek(s) && s.who == memberB),
        isEmpty);
    expect(stoppedRecorded(), isFalse);
    await settleReal(t);
    expect(find.textContaining('Recovery is low'), findsWidgets,
        reason: 'the coach who is still signed in sees the evaluation');
    await unmountLanded(t);
  });
}
