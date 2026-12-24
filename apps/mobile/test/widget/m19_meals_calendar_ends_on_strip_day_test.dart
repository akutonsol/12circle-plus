import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 19 · M18 RS-N3 (recorded gap) · Meals' calendar reached past the
// strip's day.
//
// Meals' strip ends at the app's day (`localDayProvider`, which moves on at
// midnight and on resume: M18 NP-5 / F3); its calendar button bound the
// picker's last date to `DateTime.now()`. Left open over midnight (before the
// app's day moves on), the calendar offered the real today, which the strip
// then showed as a past day with no totals or water card. The calendar now
// ends where the strip ends.
//
// MOCKED: as m18_meals_follow_the_day_test (MemberSwitchServer; the app's
// day through `localDayClock`).
// HOW TO SEE IT FAIL: meals_dashboard_screen.dart from
// cplus-run/mission19/before_copies/batch5/.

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
    // The app's day is still yesterday (late last night), while the real
    // clock is already today: Meals left open over midnight.
    final today = localDayOf(DateTime.now());
    now = DateTime(today.year, today.month, today.day - 1, 23, 30);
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

  Future<DatePickerDialog> openCalendar(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.calendar_month_rounded));
    await t.pumpAndSettle();
    return t.widget<DatePickerDialog>(find.byType(DatePickerDialog));
  }

  testWidgets('the calendar ends on the strip\'s day, not the real today',
      (t) async {
    await mount(t);
    final appDay = localDayOf(now);
    expect(find.text(_label(appDay)), findsWidgets,
        reason: 'premise: the strip ends on the app\'s day');
    final picker = await openCalendar(t);
    expect(picker.lastDate, appDay,
        reason: 'THE defect: the calendar offered the real today, past the '
            'strip\'s day');
    expect(picker.initialDate, appDay);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await close(t);
  });

  testWidgets('control: once the day moves on, the calendar reaches it too',
      (t) async {
    final c = await mount(t);
    final realToday = localDayOf(DateTime.now());
    now = realToday.add(const Duration(hours: 7));
    c.read(localDayProvider.notifier).state = localDayOf(now);
    await settle(t);
    final picker = await openCalendar(t);
    expect(picker.lastDate, realToday);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await close(t);
  });
}
