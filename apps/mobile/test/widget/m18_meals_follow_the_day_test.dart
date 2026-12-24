import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// M18 · NP-5. Meals took its day once, when it opened: left open at 23:30
// and brought back at 07:00, the screen stayed on yesterday — its totals and
// water cards (drawn only for today) went, the date strip had no chip for
// the new day, and a breakfast logged then was not in the list shown. The
// app's day moves on resume (`localDayProvider`, CL-9, set by
// `LocalDayFollower`); Meals now follows it when it was showing today.
// The real screen over a fake PostgREST (MemberSwitchServer); the day is
// moved as LocalDayFollower moves it.
//
// HOW TO SEE IT FAIL: restore meals_dashboard_screen.dart from
// cplus-run/mission18/before_copies/np5/.

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec'
];
String _label(DateTime d) => '${_months[d.month - 1]} ${d.day}';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  late DateTime now;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    // Late tonight (the strip ends at the real today, as before).
    final today = localDayOf(DateTime.now());
    now = today.add(const Duration(hours: 23, minutes: 30));
    localDayClock = () => now;
    addTearDown(() => localDayClock = DateTime.now);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {memberA: []},
      'client_nutrition_plans': {
        memberA: [
          {
            'calories_target': 2000,
            'protein_g': 120,
            'carbs_g': 200,
            'fat_g': 60
          }
        ],
      },
    });
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<ProviderContainer> mount(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(900, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: MealsDashboardScreen())));
    await settle(t);
    return ProviderScope.containerOf(
        t.element(find.byType(MealsDashboardScreen)),
        listen: false);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// The chip for [d] is drawn as the chosen one (bold).
  bool chosen(WidgetTester t, DateTime d) =>
      t.widget<Text>(find.text(_label(d)).last).style?.fontWeight ==
      FontWeight.w700;

  testWidgets('left open over midnight, Meals moves on to the new day',
      (t) async {
    final c = await mount(t);
    final today = localDayOf(now);
    expect(chosen(t, today), isTrue, reason: 'premise: on today');
    expect(find.textContaining('/120g'), findsOneWidget,
        reason: "premise: today's totals card");

    now = today.add(const Duration(days: 1, hours: 7)); // the next morning
    c.read(localDayProvider.notifier).state = localDayOf(now);
    await settle(t);

    final tomorrow = localDayOf(now);
    expect(find.text(_label(tomorrow)), findsOneWidget,
        reason: 'THE defect: the strip had no chip for the new day');
    expect(chosen(t, tomorrow), isTrue,
        reason: 'THE defect: still on yesterday');
    expect(chosen(t, today), isFalse);
    expect(find.textContaining('/120g'), findsOneWidget,
        reason: "today's totals card is drawn for the new day");
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('opened after midnight with the app never paused (review F3)',
      (t) async {
    // The app's day was read at 23:30 and moves on a resume only; the app
    // stayed in the foreground past midnight, then Meals was opened.
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final today = localDayOf(now);
    expect(c.read(localDayProvider), today, reason: "premise: the app's day");
    now = today.add(const Duration(days: 1, minutes: 10));
    final tomorrow = localDayOf(now);
    await t.binding.setSurfaceSize(const Size(900, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: MealsDashboardScreen())));
    await settle(t);
    expect(find.text(_label(tomorrow)), findsOneWidget,
        reason: 'THE defect: the strip had no chip for the new day');
    expect(chosen(t, tomorrow), isTrue,
        reason: 'THE defect: opened on yesterday as if it were today');
    expect(find.textContaining('/120g'), findsOneWidget,
        reason: "today's totals card is drawn for the new day");
    expect(c.read(localDayProvider), tomorrow,
        reason: "the app's day is moved on with it");
    await close(t);
  });

  testWidgets('control: a past day being looked at stays chosen', (t) async {
    final c = await mount(t);
    final today = localDayOf(now);
    final before = today.subtract(const Duration(days: 2));
    await t.tap(find.text(_label(before)).last);
    await settle(t);
    expect(chosen(t, before), isTrue, reason: 'premise: looking back');

    now = today.add(const Duration(days: 1, hours: 7));
    c.read(localDayProvider.notifier).state = localDayOf(now);
    await settle(t);
    expect(chosen(t, before), isTrue,
        reason: 'a day the member chose is not taken away');
    await close(t);
  });
}
