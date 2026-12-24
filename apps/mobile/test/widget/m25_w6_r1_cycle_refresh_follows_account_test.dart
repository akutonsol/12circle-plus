import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · REVIEW_S3 R1 and R2.
//
// R1: after a cycle sheet's write landed, `_runSheetWrite` refreshed the
// cycle reads only while the Women's Health SCREEN was still mounted
// (`if (screenCtx.mounted) ref.read(cycleRefreshProvider…)`). The member can
// save, swipe the sheet away and back out of Women's Health before the write
// lands; `cycleStatusProvider` is kept alive (cycle_provider.dart:21) and Home
// watches it (home_screen.dart:955), so Home kept the cycle from before the
// log. The refresh is now taken before the await, from the screen's
// container, and done after it only while the same member is signed in and
// that container is alive: never for another account.
//
// R2: S3's tests opened only the "Log period" sheet. The "Save check-in" call
// site and the "Period ended" success path are pinned here too ("swiped away,
// then it lands: the screen still refreshes").
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its token names; any request held)
// behind the REAL CycleService, under the REAL AccountScope. Home is a page
// that watches cycleStatusProvider, as home_screen.dart does.
// HOW TO SEE IT FAIL: womens_health_screen.dart from
// cplus-run/mission25/impl/W6/before/ (logs/R1_before.log).

bool _statusRead(Sent s) => s.table == 'cycle_settings' && s.method == 'GET';
bool _logPeriod(Sent s) => s.table == 'cycle_logs' && s.method == 'POST';
bool _endPeriod(Sent s) => s.table == 'cycle_logs' && s.method == 'PATCH';
bool _checkIn(Sent s) => s.table == 'cycle_symptoms' && s.method == 'POST';

/// Home: watches the kept-alive cycle status, and opens Women's Health.
class _Home extends ConsumerWidget {
  const _Home();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(cycleStatusProvider);
    return Scaffold(
        body: TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const WomensHealthScreen())),
            child: const Text('go')));
  }
}

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    server.tables['cycle_logs'] = [
      {
        'id': 'p1',
        'user_id': memberA,
        'start_date': '2026-12-01',
        'end_date': null,
      }
    ];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  int reads() => server.log.where(_statusRead).length;

  /// A on Home, Women's Health opened over it, and the sheet behind [button]
  /// open (its title [title] on screen).
  Future<void> open(WidgetTester t, String button, String title) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const AccountScope(child: MaterialApp(home: _Home())));
    await settleReal(t);
    await t.tap(find.text('go'));
    await settleReal(t);
    expect(find.byType(WomensHealthScreen), findsOneWidget, reason: 'premise');
    await t.tap(find.text(button));
    await settleReal(t);
    expect(find.text(title), findsOneWidget, reason: 'premise');
  }

  /// The request has gone out, as A, and is held.
  Future<void> sent(WidgetTester t, bool Function(Sent) match) async {
    await settleReal(t);
    expect(server.log.where(match).map((s) => s.who), [memberA],
        reason: 'premise: sent as A, and held');
  }

  /// The member swipes the sheet away (a tap on the barrier above it).
  Future<void> closeSheet(WidgetTester t, String title) async {
    await t.tapAt(const Offset(600, 20));
    await settleReal(t);
    expect(find.text(title), findsNothing,
        reason: 'premise: the sheet is gone');
    expect(find.byType(WomensHealthScreen), findsOneWidget,
        reason: 'premise: the screen is still there');
  }

  /// The member backs out of Women's Health to Home.
  Future<void> leaveScreen(WidgetTester t) async {
    t.state<NavigatorState>(find.byType(Navigator)).pop();
    // The default page transition here outlasts settleReal's 400 ms.
    await settleReal(t, rounds: 15);
    expect(find.byType(WomensHealthScreen), findsNothing,
        reason: "premise: Women's Health is gone");
    expect(find.text('go'), findsOneWidget, reason: 'premise: Home is shown');
  }

  group('R1 · the refresh follows the account, not the screen', () {
    testWidgets(
        "THE defect: saved, sheet swiped away, Women's Health left, then the "
        'log LANDS: Home (kept-alive cycle status) is read again, as A',
        (t) async {
      await open(t, 'Log period', 'Log your period');
      final hold = server.hold(_logPeriod);
      await t.tap(find.text('Save'));
      await sent(t, _logPeriod);
      await closeSheet(t, 'Log your period');
      await leaveScreen(t);
      final before = reads();
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_statusRead).skip(before).map((s) => s.who),
          [memberA],
          reason: "R1: the screen was gone, so Home kept the cycle from "
              'before the log');
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        'the same for "Save check-in": swiped away, screen left, then it lands',
        (t) async {
      await open(t, 'Log symptoms', 'How are you feeling?');
      final hold = server.hold(_checkIn);
      await t.tap(find.text('Save check-in'));
      await sent(t, _checkIn);
      await t.tapAt(const Offset(600, 20));
      await settleReal(t);
      expect(find.text('How are you feeling?'), findsNothing,
          reason: 'premise: the sheet is gone');
      await leaveScreen(t);
      final before = reads();
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_statusRead).skip(before).map((s) => s.who),
          [memberA]);
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        'A -> B with NO frame drawn (a hidden tab) while the save is out, then '
        "it lands: A's container is not refreshed, and nothing is read as B "
        "for A's screen", (t) async {
      await open(t, 'Log period', 'Log your period');
      final containerA = ProviderScope.containerOf(
          t.element(find.byType(WomensHealthScreen)),
          listen: false);
      final bump = containerA.read(cycleRefreshProvider);
      final hold = server.hold(_logPeriod);
      await t.tap(find.text('Save'));
      await sent(t, _logPeriod);
      await switchNoFrame(t, memberB);
      final before = reads();
      hold.complete();
      await settleNoFrame(t);
      expect(containerA.read(cycleRefreshProvider), bump,
          reason: "R1: A's write refreshed A's container after B had signed "
              "in: its reads would go out on B's token");
      expect(reads(), before, reason: 'nothing read before a frame');
      await settleReal(t);
      expect(t.takeException(), isNull);
      // M25 · FIX6 · M25-FIN-08(b): the check above cannot fail (nothing is
      // read before a frame). Once frames run, the status is read exactly
      // once more, as B, by B's own new generation: nothing more, for A's
      // screen.
      expect(server.log.where(_statusRead).skip(before).map((s) => s.who),
          [memberB],
          reason: "only B's own read of B's cycle: none for A's screen");
      expect(server.log.where(_logPeriod).map((s) => s.who), [memberA]);
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        'A signs out and in again while the save is out (a new generation for '
        'the same member), then it lands: nothing throws', (t) async {
      await open(t, 'Log period', 'Log your period');
      final hold = server.hold(_logPeriod);
      await t.tap(find.text('Save'));
      await sent(t, _logPeriod);
      await signOutNow(t);
      await switchTo(t, memberA);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "the old generation's container is disposed: it is not "
              'refreshed');
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });

  group('R2 · the other call sites', () {
    testWidgets(
        'control: "Save check-in" with the sheet open: the screen refreshes '
        'and the sheet closes', (t) async {
      await open(t, 'Log symptoms', 'How are you feeling?');
      final before = reads();
      await t.tap(find.text('Save check-in'));
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_checkIn).map((s) => s.who), [memberA]);
      expect(reads(), greaterThan(before));
      expect(find.text('How are you feeling?'), findsNothing);
      expect(find.byType(WomensHealthScreen), findsOneWidget);
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        '"Save check-in": the sheet is swiped away while it is out, then it '
        'LANDS: the screen still refreshes', (t) async {
      await open(t, 'Log symptoms', 'How are you feeling?');
      final hold = server.hold(_checkIn);
      await t.tap(find.text('Save check-in'));
      await sent(t, _checkIn);
      await t.tapAt(const Offset(600, 20));
      await settleReal(t);
      expect(find.text('How are you feeling?'), findsNothing,
          reason: 'premise: the sheet is gone');
      expect(find.byType(WomensHealthScreen), findsOneWidget,
          reason: 'premise: the screen is still there');
      final before = reads();
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_statusRead).skip(before).map((s) => s.who),
          [memberA],
          reason: 'R2: a closed sheet must not stop the screen showing the '
              'check-in');
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        '"Period ended" with a period in progress, the sheet open: the period '
        'is ended as A, the screen refreshes and the sheet closes', (t) async {
      await open(t, 'Log period', 'Log your period');
      final before = reads();
      await t.tap(find.text('Period ended'));
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_endPeriod).map((s) => s.who), [memberA]);
      expect(reads(), greaterThan(before));
      expect(find.text('Log your period'), findsNothing);
      expect(find.text(noOpenPeriodMessage), findsNothing);
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        '"Period ended": the sheet is swiped away while the update is out, '
        'then it LANDS: the screen still refreshes', (t) async {
      await open(t, 'Log period', 'Log your period');
      final hold = server.hold(_endPeriod);
      await t.tap(find.text('Period ended'));
      await sent(t, _endPeriod);
      await closeSheet(t, 'Log your period');
      final before = reads();
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(server.log.where(_statusRead).skip(before).map((s) => s.who),
          [memberA],
          reason: 'R2: a closed sheet must not stop the screen showing the '
              'ended period');
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });
}
