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

// Mission 32 · OW-1 · #4 (team/sweep_sec.out finding 4): Weekly Review
// "Generate" invoked `generate-communication` after `createWeeklyReview` with
// only `RoleConfirmedLoad.isCurrent(session)` between them, which changes
// only when the screen rebuilds.
//
// Coach A taps "Generate review"; while `create_weekly_review` is out B signs
// in. Until the next frame A's screen is still mounted and `isCurrent` still
// says A. When the RPC lands the screen invoked `generate-communication` with
// B's token (the function writes the draft with the service role if B can see
// the communication) and drew the generated text, A's client brief, into A's
// old tree. Now the account is asked after the await (`stoppedFor`, the B1-F9
// pattern): nothing is invoked as B and the stop is recorded. (Not drawing
// for a gone account is not asserted: the switch itself already marks the
// screen for a rebuild, so "dirty" cannot tell the two apart.)
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the roster is overridden on every generation. No frame is drawn between the
// switch and the answer (switchNoFrame / settleNoFrame).
// HOW TO SEE IT FAIL: weekly_review_screen.dart at 39be922 (logs
// eng_ow1_before.*).

const _sam = {'id': 'c1', 'first_name': 'Sam'};

bool _generate(Sent s) => s.table == 'generate-communication';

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

  /// A picks the program and Sam and taps Generate; the RPC is held.
  Future<HeldWrite> startGenerate(WidgetTester t) async {
    await mountLanded(t, pages, overrides: overrides);
    await openPage(t, 'review');
    await pumpUntil(t, () => find.text('Strength block').evaluate().isNotEmpty,
        what: "A's programs");
    await t.tap(find.text('Strength block'));
    await settleReal(t);
    await t.tap(find.text('Sam'));
    await settleReal(t);
    final w = holdA(server, 'POST', 'create_weekly_review');
    await t.tap(find.text('Generate review'));
    await pumpUntil(t, () => w.out, what: 'create_weekly_review is out');
    expect(server.log.where(_generate), isEmpty, reason: 'premise');
    return w;
  }

  /// Lets [w] answer with real time and NO frame; waits until it is answered.
  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the RPC was answered');
    await settleNoFrame(t, rounds: 12);
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'WeeklyReview.generate' &&
      '${f.error}'.contains('the signed-in account changed'));

  testWidgets(
      'THE defect: B signs in while create_weekly_review is out, the old tree '
      'is still mounted when it lands: generate-communication is not invoked '
      'as B (or anyone), nothing is drawn, the stop is recorded', (t) async {
    final w = await startGenerate(t);
    await switchNoFrame(t, memberB);
    expect(find.text('Weekly Review'), findsOneWidget,
        reason: "premise: A's review screen is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _generate(s) && s.who == memberB), isEmpty,
        reason: "THE defect: generate-communication went out with B's token");
    expect(server.log.where(_generate), isEmpty, reason: 'nor as anyone else');
    expect(stoppedRecorded(), isTrue,
        reason: 'the stop is recorded, as stoppedFor does elsewhere');
    await settleReal(t);
    expect(find.byType(SnackBar), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, no frame either: generate-communication is invoked '
      'as A once and the draft is shown (so the zero above is the owner '
      'check)', (t) async {
    final w = await startGenerate(t);
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _generate(s) && s.who == memberA).length, 1,
        reason: 'its own generation, without a frame');
    expect(server.log.where((s) => _generate(s) && s.who == memberB), isEmpty);
    expect(stoppedRecorded(), isFalse);
    await settleReal(t);
    expect(find.text('Great week, Sam.'), findsOneWidget);
    expect(find.text('Send to client'), findsOneWidget);
    await unmountLanded(t);
  });
}
