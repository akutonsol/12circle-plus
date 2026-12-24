import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · I4A-07 (REVIEW_I4_ASYNC): Women's Health's cycle sheets
// had no in-flight guard. A second tap on "Save check-in" while the first
// write was out sent it again, and when both landed the sheet was popped
// twice: the second pop closed Women's Health itself. A double "Save" in
// "Log period" inserted the period twice (a 23505 false failure where
// migration 131 is applied, a duplicate open period where it is not).
//
// Now each sheet sends one write at a time: a tap while one is out does
// nothing (no disabled styling, no new words; nothing changes at 1x). A
// write that failed leaves the sheet open, and the next tap sends again.
//
// MOCKED: support/coach_tools_server.dart behind the REAL CycleService, under
// the REAL AccountScope, with Women's Health pushed over a page that must
// still be under it afterwards (pushedPage).
// HOW TO SEE IT FAIL: womens_health_screen.dart from
// cplus-run/mission25/impl/W6/before/ (logs/I4A-07_before.log).

bool _logPeriod(Sent s) => s.table == 'cycle_logs' && s.method == 'POST';
bool _openRead(Sent s) =>
    s.table == 'cycle_logs' &&
    s.method == 'GET' &&
    s.query.contains('end_date');
bool _checkIn(Sent s) => s.table == 'cycle_symptoms' && s.method == 'POST';

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    server.tables['cycle_logs'] = [];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// Women's Health for A, over a first page, and the sheet behind [button].
  Future<Routes> open(WidgetTester t, String button, String title) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    final routes = Routes();
    await t.pumpWidget(
        AccountScope(child: pushedPage(routes, const WomensHealthScreen())));
    await settleReal(t);
    await t.tap(find.text('go'));
    await settleReal(t);
    await t.tap(find.text(button));
    await settleReal(t);
    expect(find.text(title), findsOneWidget, reason: 'premise');
    return routes;
  }

  testWidgets(
      'THE defect: "Save check-in" tapped twice while the first is out: one '
      "write, and Women's Health is still there when it lands", (t) async {
    await open(t, 'Log symptoms', 'How are you feeling?');
    final hold = server.hold(_checkIn);
    await t.tap(find.text('Save check-in'));
    await settleReal(t);
    await t.tap(find.text('Save check-in'));
    await settleReal(t);
    expect(server.log.where(_checkIn).map((s) => s.who), [memberA],
        reason: 'I4A-07: the second tap sent the check-in again');
    hold.complete();
    await settleReal(t);
    expect(t.takeException(), isNull);
    expect(find.text('How are you feeling?'), findsNothing,
        reason: 'the sheet closes once');
    expect(find.byType(WomensHealthScreen), findsOneWidget,
        reason: "I4A-07: the second pop closed Women's Health itself");
    expect(reported, isEmpty);
    await unmountAll(t);
  });

  testWidgets(
      '"Save" in "Log period" tapped twice while the first is out: the period '
      'is inserted once', (t) async {
    await open(t, 'Log period', 'Log your period');
    final hold = server.hold(_logPeriod);
    await t.tap(find.text('Save'));
    await settleReal(t);
    await t.tap(find.text('Save'));
    await settleReal(t);
    expect(server.log.where(_logPeriod).map((s) => s.who), [memberA],
        reason: 'I4A-07: a second insert of the same period');
    hold.complete();
    await settleReal(t);
    expect(t.takeException(), isNull);
    expect(find.byType(WomensHealthScreen), findsOneWidget);
    expect(reported, isEmpty);
    await unmountAll(t);
  });

  testWidgets(
      '"Period ended" tapped while the "Save" of the same sheet is out: '
      'nothing more is sent', (t) async {
    await open(t, 'Log period', 'Log your period');
    final hold = server.hold(_logPeriod);
    await t.tap(find.text('Save'));
    await settleReal(t);
    await t.tap(find.text('Period ended'));
    await settleReal(t);
    expect(server.log.where(_openRead), isEmpty,
        reason: 'one write at a time per sheet');
    hold.complete();
    await settleReal(t);
    expect(t.takeException(), isNull);
    expect(find.byType(WomensHealthScreen), findsOneWidget);
    await unmountAll(t);
  });

  testWidgets(
      'control: a save that FAILED leaves the sheet open, and the next tap '
      'sends again', (t) async {
    await open(t, 'Log symptoms', 'How are you feeling?');
    server.failing = _checkIn;
    await t.tap(find.text('Save check-in'));
    await settleReal(t);
    expect(find.text(cycleSaveFailedMessage), findsOneWidget,
        reason: 'premise');
    server.failing = (_) => false;
    await t.tap(find.text('Save check-in'));
    await settleReal(t);
    expect(server.log.where(_checkIn).length, 2,
        reason: 'the guard is released when the write ends');
    expect(find.text('How are you feeling?'), findsNothing);
    expect(find.byType(WomensHealthScreen), findsOneWidget);
    expect(reported.map((f) => f.origin), ['WomensHealthScreen.logSymptoms']);
    await unmountAll(t);
  });

  testWidgets('control: one tap, one write, the sheet closes', (t) async {
    await open(t, 'Log period', 'Log your period');
    await t.tap(find.text('Save'));
    await settleReal(t);
    expect(server.log.where(_logPeriod).map((s) => s.who), [memberA]);
    expect(find.text('Log your period'), findsNothing);
    expect(find.byType(WomensHealthScreen), findsOneWidget);
    expect(reported, isEmpty);
    await unmountAll(t);
  });
}
