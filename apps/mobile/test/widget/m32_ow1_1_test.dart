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
}
