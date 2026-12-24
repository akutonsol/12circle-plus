import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · W1 · X-5b (REVIEW_S1 X-5; M25 S2 recorded it, not fixed):
// `CycleService.endCurrentPeriod` UPDATEs the open period by id with no
// `.select`, so PostgREST answers 204 whether one row was changed or none,
// and the method answered true ("period ended") either way.
//
// WHY the row matters: the bool is the only success signal the "Period ended"
// button has. womens_health_screen.dart `_runSheetWrite` takes true as done:
// it refreshes the cycle (cycleRefreshProvider) and closes the sheet. An
// UPDATE that matched no row (an RLS refusal, or the row deleted between the
// read and the write) closed the sheet as if the period had ended, nothing
// was recorded, and the period stayed open. (M26 · FOLLOW2 · REVIEW_W1 F1: a
// row already ended meanwhile still matches, the filter being its id.)
//
// The fix: the UPDATE asks for the `id` of the row it changed; none back is
// a StateError (as the account-change branch throws), which the caller
// already records under 'WomensHealthScreen.endCurrentPeriod' and answers
// with its existing failure words (cycleSaveFailedMessage), the sheet kept
// open. It is NOT `false`: false shows noOpenPeriodMessage ("There is no
// period in progress to end."), which is not what happened. Same filters,
// same body; the S2 account check is unchanged.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// a write with `select=` answers one row, or none under `zeroRows`) behind
// the REAL CycleService and, below, the REAL Women's Health screen under the
// REAL AccountScope.
// HOW TO SEE IT FAIL: cycle_service.dart from
// cplus-run/mission26/impl/W1/before/ (logs/X5b_before.log).

bool _patch(Sent s) => s.table == 'cycle_logs' && s.method == 'PATCH';

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];
  final end = DateTime(2026, 12, 9);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.tables['cycle_logs'] = [
      {'id': 'log-a', 'user_id': memberA, 'start_date': '2026-12-04'},
    ];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  group('the service', () {
    setUp(() => signInAs(memberA));

    test(
        'THE defect: the UPDATE changed no row -> not "ended": a StateError '
        'for the caller to record', () async {
      server.zeroRows = _patch;
      Object? out;
      try {
        out = await CycleService().endCurrentPeriod(end);
      } catch (e) {
        out = e;
      }
      expect(
          out,
          isA<StateError>().having(
              (e) => e.message, 'message', contains('no row was updated')),
          reason: 'X-5b: it answered true ("period ended") for a write that '
              'changed nothing');
      expect(
          server.writes.map((s) => '${s.method} ${s.who}'), ['PATCH $memberA'],
          reason: 'one UPDATE, as A, as before');
      expect(reported, isEmpty,
          reason: 'the caller records what it catches, once');
    });

    test(
        'the UPDATE asks for the id of the row it changed, with the same '
        'filter and body as before', () async {
      expect(await CycleService().endCurrentPeriod(end), isTrue);
      final patch = server.writes.single;
      expect(patch.query, contains('select=id'),
          reason: 'X-5b: without it a 0-row UPDATE cannot be told apart');
      expect(patch.query, contains('id=eq.log-a'));
      expect(patch.json, {'end_date': '2026-12-09'});
    });

    test('control: one row changed -> true, as before', () async {
      expect(await CycleService().endCurrentPeriod(end), isTrue);
      expect(server.log.map((s) => '${s.method} ${s.table} ${s.who}'), [
        'GET cycle_logs $memberA',
        'PATCH cycle_logs $memberA',
      ]);
      expect(reported, isEmpty);
    });

    test('control: no open period -> false, nothing written, as before',
        () async {
      server.tables['cycle_logs']!.clear();
      expect(await CycleService().endCurrentPeriod(end), isFalse);
      expect(server.writes, isEmpty);
    });
  });

  group('the "Period ended" button', () {
    /// The screen for A under the real AccountScope, the period sheet open.
    Future<void> openSheet(WidgetTester t) async {
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 3000);
      addTearDown(t.view.reset);
      await t.runAsync(() => signInAs(memberA));
      await t.pumpWidget(
          const AccountScope(child: MaterialApp(home: WomensHealthScreen())));
      await settleReal(t);
      await t.tap(find.text('Log period'));
      await settleReal(t);
      expect(find.text('Log your period'), findsOneWidget, reason: 'premise');
    }

    testWidgets(
        'THE defect: the UPDATE changed no row -> the sheet stays open and '
        'says the existing failure words; recorded once', (t) async {
      await openSheet(t);
      server.zeroRows = _patch;
      await t.tap(find.text('Period ended'));
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_patch).map((s) => s.who), [memberA],
          reason: 'premise: the UPDATE went out, as A');
      expect(find.text('Log your period'), findsOneWidget,
          reason: 'X-5b: the sheet closed as if the period had ended');
      expect(find.text(cycleSaveFailedMessage), findsOneWidget);
      expect(find.text(noOpenPeriodMessage), findsNothing,
          reason: 'there WAS a period in progress');
      expect(reported.map((f) => f.origin),
          ['WomensHealthScreen.endCurrentPeriod']);
      await unmountAll(t);
    });

    testWidgets('control: one row changed -> the sheet closes, as before',
        (t) async {
      await openSheet(t);
      await t.tap(find.text('Period ended'));
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_patch).map((s) => s.who), [memberA]);
      expect(find.text('Log your period'), findsNothing);
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });
}
