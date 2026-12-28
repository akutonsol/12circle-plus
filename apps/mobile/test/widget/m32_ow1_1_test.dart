import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-1 · #1 (team/sweep_sec.out finding 1): Weekly Review "Send"
// made two writes in a row with no account check between them.
//
// Coach A taps "Send to client". `sendReviewedCommunication` awaits
// `update_communication`; while it is out A's session ends and B signs in.
// Until the next frame A's screen is still mounted. When the save lands the
// function called `send_communication` straight away, with B's token. An
// admin or content-manager B is allowed to (migration 231), so A's message
// went to A's client approved by B, who never saw it. Now the account is
// asked after the save (`stoppedFor`, the B1-F9 pattern): nothing is sent as
// B and the stop is recorded. (The screen also no longer sets its state for
// a gone account; that is not asserted: the switch itself already marks the
// screen for a rebuild, so "dirty" cannot tell the two apart.)
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the roster is overridden on every generation; B is an admin. No frame is
// drawn between the switch and the answer (switchNoFrame / settleNoFrame).
// HOW TO SEE IT FAIL: weekly_review_screen.dart at 39be922 (logs
// eng_ow1_before.*).

const _sam = {'id': 'c1', 'first_name': 'Sam'};

bool _send(Sent s) => s.table == 'send_communication';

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
      {'id': memberA, 'role': 'coach'},
      {'id': memberB, 'role': 'admin'},
    ];
    server.tables['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': memberA},
    ];
    server.answers['create_weekly_review'] = {
      'status': 'ok',
      'communication_id': 'comm-1',
      'week_summary': {'completion': 80},
    };
    server.answers['generate-communication'] = {
      'client_text': 'Great week, Sam.',
      'coach_text': 'Solid adherence.',
    };
  });
  tearDown(resetFailureSink);

  final pages = {'review': () => const WeeklyReviewScreen()};
  final overrides = [
    coachClientsProvider.overrideWith((ref) async => [_sam]),
  ];

  /// A has a generated draft on screen, taps Send; the save is held.
  Future<HeldWrite> startSend(WidgetTester t) async {
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'review');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: "A's programs");
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    await t.tap(find.text('Sam'));
    await settleReal(t);
    await t.tap(find.text('Generate review'));
    await pumpUntil(t, () => find.text('Send to client').evaluate().isNotEmpty,
        what: 'the draft');
    await settleReal(t);
    expect(find.text('Great week, Sam.'), findsOneWidget, reason: 'premise');
    final w = holdA(server, 'POST', 'update_communication');
    await t.tap(find.text('Send to client'));
    await pumpUntil(t, () => w.out, what: 'the save is out');
    expect(server.log.where(_send), isEmpty, reason: 'premise: not sent yet');
    return w;
  }

  /// Lets [w] answer with real time and NO frame; waits until it is answered.
  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the save was answered');
    await settleNoFrame(t, rounds: 12);
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'WeeklyReview.send' &&
      '${f.error}'.contains('the signed-in account changed'));

  testWidgets(
      'THE defect: B signs in while the save is out, the old tree is still '
      'mounted when it lands: nothing is sent as B (or anyone), nothing is '
      'drawn, the stop is recorded', (t) async {
    final w = await startSend(t);
    await switchNoFrame(t, memberB);
    expect(find.text('Weekly Review'), findsOneWidget,
        reason: "premise: A's review screen is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _send(s) && s.who == memberB), isEmpty,
        reason: "THE defect: send_communication went out with B's token");
    expect(server.log.where(_send), isEmpty, reason: 'nor as anyone else');
    expect(stoppedRecorded(), isTrue,
        reason: 'the stop is recorded, as stoppedFor does elsewhere');
    await settleReal(t);
    expect(find.byType(SnackBar), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, no frame either: the review is sent as A once and '
      'A is told (so the zero above is the owner check)', (t) async {
    final w = await startSend(t);
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _send(s) && s.who == memberA).length, 1,
        reason: 'its own send, without a frame');
    expect(server.log.where((s) => _send(s) && s.who == memberB), isEmpty);
    expect(stoppedRecorded(), isFalse);
    await settleReal(t);
    expect(find.text('Sent to client ✓'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    await unmountLanded(t);
  });

  // ── Mission 33 · PK-7 (survey D12; team/ow1_qa_r2.out notes 2 and 4) ──
  // The screen's own `stillSignedIn(owner)` checks after
  // `generateCommunication` (weekly_review_screen.dart:126) and after
  // `sendReviewedCommunication` (:147) had no test, and no test covered a
  // plain sign-out or A -> B -> A while the save was out.
  //
  // "Nothing drawn" is checked BEFORE any frame, as m32_ow2_6 does: the
  // tap's own setState is drawn first (`t.pump()` while A is signed in), so
  // the screen's element is clean; a switch alone does not dirty it (the
  // gate's watch flushes on the next frame), so a dirty element afterwards is
  // the answer's setState. Each control shows the probe sees a real setState
  // on the same path with no switch.
  // HOW TO SEE IT FAIL: drop `|| !stillSignedIn(owner)` at :126 / :147, or
  // the PK-7 mutants in cplus-run/autonomous-48h/mission33 (lead runs them).

  /// A has picked the program and Sam and taps Generate review; [hold] is
  /// held. The tap's own setState is drawn before this returns.
  Future<HeldWrite> startGenerate(
      WidgetTester t, HeldWrite Function() hold) async {
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'review');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: "A's programs");
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    await t.tap(find.text('Sam'));
    await settleReal(t);
    final w = hold();
    await t.tap(find.text('Generate review'));
    await pumpUntil(t, () => w.out, what: 'the held request is out');
    await t.pump(); // the tap's own setState drawn, A still signed in
    return w;
  }

  Element screenOf(WidgetTester t) =>
      t.element(find.byType(WeeklyReviewScreen));

  testWidgets(
      'PK-7 (:126): B signs in while generate-communication is out: A\'s '
      'drafts are not set into the old tree (clean before any frame) and '
      'never shown', (t) async {
    final w = await startGenerate(
        t, () => holdA(server, 'POST', 'generate-communication'));
    final screen = screenOf(t);
    expect(screen.dirty, isFalse, reason: 'premise: drawn');
    await switchNoFrame(t, memberB);
    expect(find.text('Weekly Review'), findsWidgets,
        reason: "premise: A's review screen is still mounted (no frame)");
    expect(screen.dirty, isFalse, reason: 'premise: a switch alone does not '
        'dirty the screen before a frame');
    await releaseNoFrame(t, w);
    expect(screen.dirty, isFalse,
        reason: "THE gap (:126): A's drafts were set (setState) into the "
            'tree B is on');
    expect(server.log.where((s) => s.who == memberB), isEmpty,
        reason: 'nothing is sent as B');
    await settleReal(t);
    expect(find.text('Great week, Sam.'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 control (:126): no switch, no frame: the drafts are set (dirty '
      'before the frame) and shown', (t) async {
    final w = await startGenerate(
        t, () => holdA(server, 'POST', 'generate-communication'));
    final screen = screenOf(t);
    expect(screen.dirty, isFalse, reason: 'premise');
    await releaseNoFrame(t, w);
    expect(screen.dirty, isTrue,
        reason: 'the probe sees a real setState before any frame');
    await settleReal(t);
    expect(find.text('Great week, Sam.'), findsOneWidget);
    await unmountLanded(t);
  });

  /// A has a generated draft on screen and taps Send; the save lands and
  /// `send_communication` is held. The tap's setState is drawn.
  Future<HeldWrite> startSendHeldAtSend(WidgetTester t) async {
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'review');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: "A's programs");
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    await t.tap(find.text('Sam'));
    await settleReal(t);
    await t.tap(find.text('Generate review'));
    await pumpUntil(t, () => find.text('Send to client').evaluate().isNotEmpty,
        what: 'the draft');
    await settleReal(t);
    final w = holdA(server, 'POST', 'send_communication');
    await t.tap(find.text('Send to client'));
    await pumpUntil(t, () => w.out, what: 'send_communication is out');
    await t.pump(); // the tap's own setState drawn, A still signed in
    return w;
  }

  testWidgets(
      'PK-7 (:147): B signs in while send_communication is out: the result is '
      'not set into the old tree (clean before any frame) and never shown',
      (t) async {
    final w = await startSendHeldAtSend(t);
    final screen = screenOf(t);
    expect(screen.dirty, isFalse, reason: 'premise: drawn');
    await switchNoFrame(t, memberB);
    expect(screen.dirty, isFalse, reason: 'premise: a switch alone does not '
        'dirty the screen before a frame');
    await releaseNoFrame(t, w);
    expect(screen.dirty, isFalse,
        reason: "THE gap (:147): A's send result was set (setState) into the "
            'tree B is on');
    expect(server.log.where((s) => _send(s) && s.who == memberB), isEmpty);
    await settleReal(t);
    expect(find.text('Sent to client ✓'), findsNothing);
    expect(find.text('Send failed.'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 control (:147): no switch, no frame: the result is set (dirty '
      'before the frame) and A is told', (t) async {
    final w = await startSendHeldAtSend(t);
    final screen = screenOf(t);
    expect(screen.dirty, isFalse, reason: 'premise');
    await releaseNoFrame(t, w);
    expect(screen.dirty, isTrue,
        reason: 'the probe sees a real setState before any frame');
    await settleReal(t);
    expect(find.text('Sent to client ✓'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 (sign-out): A signs out while the save is out, nobody signs in: '
      'nothing is sent (as anyone, signed out included), the stop is recorded',
      (t) async {
    final w = await startSend(t);
    await switchNoFrame(t, null);
    expect(Supabase.instance.client.auth.currentUser, isNull,
        reason: 'premise: signed out');
    await releaseNoFrame(t, w);
    expect(server.log.where(_send), isEmpty,
        reason: 'THE gap: a sign-out is an account change too; '
            'send_communication went out with no account');
    expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
    await settleReal(t);
    expect(find.text('Sent to client ✓'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'PK-7 (A -> B -> A): A is signed in again when the save lands (no frame '
      'between): the review is sent once, as A, and no stop is recorded',
      (t) async {
    final w = await startSend(t);
    await switchNoFrame(t, memberB);
    await switchNoFrame(t, memberA);
    expect(Supabase.instance.client.auth.currentUser?.id, memberA,
        reason: 'premise: A again');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _send(s) && s.who == memberA), hasLength(1),
        reason: 'the account that wrote it is the one signed in: it goes on');
    expect(server.log.where((s) => _send(s) && s.who != memberA), isEmpty);
    expect(stoppedRecorded(), isFalse,
        reason: 'A -> B -> A is not a stop for A');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });
}
