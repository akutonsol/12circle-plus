import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · W4 · M26-TRI-04 (TRIAGE_M26 §5; the M25-SEC-04 / FIX5 class),
// the sites W2 deferred to W4 (pinned in `_allowedAfterAwait`):
//  * Nutrition › Log Meal (nutrition_screen.dart `_showAddMealSheet`): the
//    day's meals and totals (`overviewTodayLogsProvider`,
//    `refreshAfterMealLogged`);
//  * Meals › add (meals_dashboard_screen.dart `_showAddSheet`): the day's
//    list and the same totals;
//  * Intake › Choose Coach (intake_flow_screen.dart `_selectCoach`): the
//    member's coach (`assignedCoachProvider`).
// Each refresh ran through the screen's own `ref` and only `if (mounted)`;
// the meal sheets called it at all only while the sheet was still open and
// its member signed in. AccountScope gives every account generation its own
// container and unmounts the old one at a switch. After A -> B -> A while
// the write was out, the write lands for A, but the screen (and sheet) that
// started it are gone: nothing was re-read, and what A's NEW generation had
// read before the write landed stayed until the next read. Nothing crossed
// accounts. (TRIAGE_M26 called the meal sites "300 ms post-write delay
// only: negligible"; the window is the whole write, as this shows.)
//
// Each site now takes its container (and member) before the write and
// refreshes through `refreshForAccount(container, owner, …)`: the container
// A's generation holds NOW, and nothing when A is not signed in. Each has
// the A -> B control (nothing re-read, for B or as A) and a no-switch
// control (re-read, as before).
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the write
// is held); the re-read providers are overridden with counting reads on
// every generation's container (AccountScope.overrides), as FIX5's and
// M26 · W1's tests do.
// HOW TO SEE IT FAIL: the three lib files from
// cplus-run/mission26/impl/W4/before/ (logs/TRI04_before.log).
// M26 · FOLLOW2 · REVIEW_W4 F3: the "B signs in inside the 300 ms" control
// waits for the sheet's own next act after it hands the meal on (its success
// dialog), not for a fixed time, and checks that nothing was read before B
// signs in; so it cannot pass because the answer came after B.
// M26 · FOLLOW2 · REVIEW_W4 F9: the sheet closed while the meal is out, no
// switch: the screen still reads the day again.

const _coach = {
  'id': 'coach-a',
  'first_name': 'Avery',
  'last_name': 'Stone',
  'coach_title': 'Strength Coach',
  'is_full': false,
};

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];
  final reads = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    reads.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB])
        {'id': u, 'role': 'client', 'onboarding_step': 23},
    ];
  });
  tearDown(resetFailureSink);

  int readsOf(String which) => reads[which] ?? 0;
  void count(String which) => reads[which] = readsOf(which) + 1;

  final overrides = <Override>[
    todayNutritionProvider.overrideWith((ref) async {
      count('totals');
      return const <String, double>{};
    }),
    overviewTodayLogsProvider.overrideWith((ref) async {
      count('overview');
      return const <Map<String, dynamic>>[];
    }),
    assignedCoachProvider.overrideWith((ref) async {
      count('coach');
      return null;
    }),
    availableCoachesProvider.overrideWith((ref) async => const [_coach]),
  ];

  Future<void> mount(WidgetTester t, Widget home,
      {NavigatorObserver? routes}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 2600);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(
        overrides: overrides,
        child: MaterialApp(
            navigatorObservers: [if (routes != null) routes], home: home)));
    await settleReal(t);
  }

  /// M26 · FOLLOW2 · REVIEW_W4 F9: the member closes the sheet (as the back
  /// gesture does) while the meal is out.
  Future<void> closeSheet(WidgetTester t) async {
    expect(find.byType(BottomSheet), findsOneWidget,
        reason: 'premise: the sheet is up');
    Navigator.of(t.element(find.byType(BottomSheet))).pop();
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    // The sheet itself: while saving, its button draws no words.
    expect(find.byType(BottomSheet), findsNothing,
        reason: 'premise: the sheet is gone');
  }

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
  }

  /// The write lands: real time for its answer, then the meal callback's
  /// own 300 ms (fake time, exactly), then frames.
  Future<void> land(WidgetTester t, Completer<void> hold) async {
    hold.complete();
    await settleReal(t);
    await t.pump(const Duration(milliseconds: 400));
    await settleReal(t);
  }

  /// The day's meal list reads (`getLogsForDate`, ordered by time) as [who];
  /// the week's activity reads the same table unordered, and is not this.
  /// The meal written.
  Iterable<Sent> meals() =>
      server.writes.where((w) => w.table == 'nutrition_logs');

  Iterable<Sent> listReadsAs(String who) => server.log.where((s) =>
      s.method == 'GET' &&
      s.table == 'nutrition_logs' &&
      s.query.contains('order=logged_at') &&
      s.who == who);

  group('Nutrition › Log Meal (_showAddMealSheet)', () {
    Future<Completer<void>> logHeld(WidgetTester t,
        {NavigatorObserver? routes}) async {
      await mount(t, const NutritionScreen(), routes: routes);
      await t.tap(find.text('Log Meal').first);
      await settleReal(t);
      await t.tap(find.text('Chicken Breast'));
      await settleReal(t, rounds: 2);
      final hold = server.hold((s) => s.table == 'nutrition_logs' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.text('Log Chicken Breast'));
      await pumpUntil(t, () => meals().isNotEmpty, what: 'the meal is out');
      expect(meals().single.who, memberA, reason: 'premise: as A');
      return hold;
    }

    testWidgets(
        "THE defect: A -> B -> A while the meal is out, then it lands: A's "
        "NEW screen reads the day's meals and totals again", (t) async {
      final hold = await logHeld(t);
      await aba(t);
      final overview = readsOf('overview');
      final totals = readsOf('totals');
      expect(overview, greaterThan(0),
          reason: "premise: A's new generation read them before it landed");
      await land(t, hold);
      expect(readsOf('overview'), overview + 1,
          reason: 'M26-TRI-04: the refresh needed the sheet and the screen '
              'that were gone at the switch: nothing was read again');
      expect(readsOf('totals'), totals + 1);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      final hold = await logHeld(t);
      await switchTo(t, memberB);
      await settleReal(t);
      final overview = readsOf('overview');
      final totals = readsOf('totals');
      final asA = server.log.where((s) => s.who == memberA).length;
      final asB = server.log.where((s) => s.who == memberB).length;
      await land(t, hold);
      expect(readsOf('overview'), overview);
      expect(readsOf('totals'), totals);
      expect(server.log.where((s) => s.who == memberA).length, asA,
          reason: 'nothing more is sent as A');
      expect(server.log.where((s) => s.who == memberB).length, asB,
          reason: 'nothing is sent for B either');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: the meal lands as A, and B signs in before the refresh '
        "(the screen's 300 ms): nothing is read again for B", (t) async {
      final routes = Routes();
      final hold = await logHeld(t, routes: routes);
      final pushed = routes.pushed;
      final beforeAnswer = readsOf('overview');
      hold.complete();
      // M26 · FOLLOW2 · REVIEW_W4 F3: until the meal's answer HAS reached the
      // sheet: it hands the meal on (`onLogged`), then pushes its success
      // dialog. No time passes on the fake clock (the 300 ms).
      await pumpUntil(t, () => routes.pushed > pushed,
          what: 'the sheet had its answer');
      expect(readsOf('overview'), beforeAnswer,
          reason: "premise: the screen's 300 ms has not run out");
      await t.runAsync(() => signInAs(memberB));
      await settleNoFrame(t);
      // B's generation is drawn and reads, still inside the 300 ms.
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      await t.pump(const Duration(milliseconds: 50));
      final overview = readsOf('overview');
      final totals = readsOf('totals');
      expect(overview, greaterThan(0), reason: "premise: B's screen read");
      await t.pump(const Duration(milliseconds: 400));
      await settleReal(t);
      expect(readsOf('overview'), overview,
          reason: "the refresh is A's: A is not signed in, nothing is read");
      expect(readsOf('totals'), totals);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('control: no switch: read again, as before', (t) async {
      final hold = await logHeld(t);
      final overview = readsOf('overview');
      final totals = readsOf('totals');
      await land(t, hold);
      expect(readsOf('overview'), overview + 1);
      expect(readsOf('totals'), totals + 1);
      await unmountAll(t);
    });

    testWidgets(
        'F9: no switch, the sheet closed while the meal is out, then it '
        'lands: the screen still reads the day again', (t) async {
      final hold = await logHeld(t);
      await closeSheet(t);
      final overview = readsOf('overview');
      final totals = readsOf('totals');
      await land(t, hold);
      expect(readsOf('overview'), overview + 1,
          reason: 'the meal is in: a closed sheet must not leave the old day');
      expect(readsOf('totals'), totals + 1);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  group('Meals › add (_showAddSheet)', () {
    Future<Completer<void>> logHeld(WidgetTester t) async {
      await mount(t, const MealsDashboardScreen());
      await t.tap(find.text('+ Log a meal'));
      await settleReal(t);
      await t.tap(find.text('Chicken Breast').first);
      await settleReal(t, rounds: 2);
      final hold = server.hold((s) => s.table == 'nutrition_logs' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.textContaining('Log Chicken Breast').first);
      await pumpUntil(t, () => meals().isNotEmpty, what: 'the meal is out');
      expect(meals().single.who, memberA, reason: 'premise: as A');
      return hold;
    }

    testWidgets(
        "THE defect: A -> B -> A while the meal is out, then it lands: A's "
        "NEW dashboard reads the day's list and totals again", (t) async {
      final hold = await logHeld(t);
      await aba(t);
      final list = listReadsAs(memberA).length;
      final totals = readsOf('totals');
      expect(totals, greaterThan(0),
          reason: "premise: A's new generation read them before it landed");
      await land(t, hold);
      expect(listReadsAs(memberA).length, list + 1,
          reason: 'M26-TRI-04: the refresh needed the sheet and the screen '
              'that were gone at the switch: nothing was read again');
      expect(readsOf('totals'), totals + 1);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      final hold = await logHeld(t);
      await switchTo(t, memberB);
      await settleReal(t);
      final totals = readsOf('totals');
      final asA = server.log.where((s) => s.who == memberA).length;
      final asB = server.log.where((s) => s.who == memberB).length;
      final listB = listReadsAs(memberB).length;
      await land(t, hold);
      expect(readsOf('totals'), totals);
      expect(listReadsAs(memberB).length, listB);
      expect(server.log.where((s) => s.who == memberA).length, asA,
          reason: 'nothing more is sent as A');
      expect(server.log.where((s) => s.who == memberB).length, asB,
          reason: 'nothing is sent for B either');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('control: no switch: read again, as before', (t) async {
      final hold = await logHeld(t);
      final list = listReadsAs(memberA).length;
      final totals = readsOf('totals');
      await land(t, hold);
      expect(listReadsAs(memberA).length, list + 1);
      expect(readsOf('totals'), totals + 1);
      await unmountAll(t);
    });

    testWidgets(
        'F9: no switch, the sheet closed while the meal is out, then it '
        'lands: the dashboard still reads the day again', (t) async {
      final hold = await logHeld(t);
      await closeSheet(t);
      final list = listReadsAs(memberA).length;
      final totals = readsOf('totals');
      await land(t, hold);
      expect(listReadsAs(memberA).length, list + 1,
          reason: 'the meal is in: a closed sheet must not leave the old list');
      expect(readsOf('totals'), totals + 1);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  group('Intake › Choose Coach (_selectCoach)', () {
    /// The app's coach read, drawn beside the flow as Home's coach card
    /// would draw it.
    Widget page() => Column(children: [
          Consumer(builder: (context, ref, _) {
            ref.watch(assignedCoachProvider);
            return const SizedBox(height: 1);
          }),
          const Expanded(child: IntakeFlowScreen()),
        ]);

    Future<Completer<void>> chooseHeld(WidgetTester t) async {
      await mount(t, Scaffold(body: page()));
      expect(find.text('Select Coach'), findsOneWidget,
          reason: 'premise: the flow opened on Choose Coach');
      final hold = server
          .hold((s) => s.table == 'coach_client_relationships' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.text('Select Coach'));
      // The link itself (the flow also saves its step to user_profiles).
      Iterable<Sent> links() =>
          server.writes.where((w) => w.table == 'coach_client_relationships');
      await pumpUntil(t, () => links().isNotEmpty, what: 'the link is out');
      expect(links().single.who, memberA, reason: 'premise: as A');
      return hold;
    }

    testWidgets(
        "THE defect: A -> B -> A while the link is out, then it lands: A's "
        'NEW generation reads her coach again', (t) async {
      final hold = await chooseHeld(t);
      await aba(t);
      final coach = readsOf('coach');
      expect(coach, greaterThan(1),
          reason: "premise: A's new generation read it before it landed");
      await land(t, hold);
      expect(readsOf('coach'), coach + 1,
          reason: 'M26-TRI-04: the refresh ran only `if (mounted)`, on the '
              'step gone at the switch: nothing was read again');
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again; nothing more is sent as A', (t) async {
      final hold = await chooseHeld(t);
      await switchTo(t, memberB);
      await settleReal(t);
      final coach = readsOf('coach');
      final asA = server.log.where((s) => s.who == memberA).length;
      final asB = server.log.where((s) => s.who == memberB).length;
      await land(t, hold);
      expect(readsOf('coach'), coach);
      expect(server.log.where((s) => s.who == memberA).length, asA);
      expect(server.log.where((s) => s.who == memberB).length, asB,
          reason: 'nothing is sent for B either');
      await unmountAll(t);
    });

    testWidgets('control: no switch: read again, as before', (t) async {
      final hold = await chooseHeld(t);
      final coach = readsOf('coach');
      await land(t, hold);
      expect(readsOf('coach'), coach + 1);
      await unmountAll(t);
    });
  });
}
