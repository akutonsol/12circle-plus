// M15 · every meal logged on the Meals dashboard can be found there.
//
// The add sheet offers five meal types (the five `nutrition_logs.meal_type`
// allows), but the dashboard's tabs were Breakfast, Lunch and Dinner, and its
// list shows one tab's meals: a Snack or a Protein shake was logged, counted in
// the day's totals, and never listed. The sheet also opened on Breakfast
// whatever tab the member was on, so a meal added from Dinner was saved as a
// breakfast.
//
// HOW TO SEE IT FAIL: copy the pre-M15 meals_dashboard_screen.dart in: every
// test here fails but the POSITIVE CONTROL.
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/domain/meal_row.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    Map<String, Object?> meal(String type, String food) => {
          'id': 'meal-$food', 'user_id': memberA, 'meal_type': type,
          'food_name': food, 'calories': 200, 'protein': 10, 'carbs': 20,
          'fat': 5, 'amount_g': 100, 'serving_unit': 'g',
          'logged_at': DateTime.now().toUtc().toIso8601String(),
        };
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {
        memberA: [
          meal('breakfast', 'Porridge'),
          meal('snack', 'Rice cakes'),
          meal('protein_shake', 'Whey shake'),
        ],
      },
      'client_nutrition_plans': {
        memberA: [
          {'calories_target': 2000, 'protein_g': 120, 'carbs_g': 200, 'fat_g': 60}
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

  Future<void> mount(WidgetTester t, {Size size = const Size(900, 3000)}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: MealsDashboardScreen())));
    await settle(t);
    expect(find.text('Porridge'), findsOneWidget, reason: 'premise');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// The dashboard's tab for [type] (the add sheet is not open).
  Finder tab(String type) => find.text(mealTypeLabel(type)!);

  /// Where five labels do not fit the card, its row scrolls to them.
  Future<void> tapTab(WidgetTester t, String type) async {
    await t.ensureVisible(tab(type));
    await t.pump();
    await t.tap(tab(type));
    await settle(t, 3);
  }

  testWidgets('a tab for each of the five meal types, in the day\'s order',
      (t) async {
    await mount(t);
    for (final type in mealTypeOrder) {
      expect(tab(type), findsOneWidget, reason: 'no $type tab');
    }
    final xs = [for (final type in mealTypeOrder) t.getCenter(tab(type)).dx];
    expect(xs, [...xs]..sort());
    await close(t);
  });

  for (final (type, food) in [
    ('snack', 'Rice cakes'),
    ('protein_shake', 'Whey shake'),
  ]) {
    testWidgets('a logged $type is listed under its tab', (t) async {
      await mount(t);
      expect(find.text(food), findsNothing, reason: 'premise: on Breakfast');
      expect(tab(type), findsOneWidget,
          reason: 'THE defect: no tab lists a $type');
      await tapTab(t, type);
      expect(find.text(food), findsOneWidget);
      expect(find.text('Porridge'), findsNothing);
      await close(t);
    });
  }

  testWidgets('320 wide at 2x text: every tab is there and can be reached',
      (t) async {
    t.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final previous = FlutterError.onError;
    final here = <String>[];
    FlutterError.onError = (d) {
      if (d.exceptionAsString().contains('overflowed')) {
        // (The calorie and coach cards overflow here on base too.)
        if ('${d.informationCollector?.call()}'.contains('_MealTab')) {
          here.add(d.exceptionAsString());
        }
        return;
      }
      previous?.call(d);
    };
    addTearDown(() => FlutterError.onError = previous);
    await mount(t, size: const Size(320, 3000));
    for (final type in mealTypeOrder) {
      await tapTab(t, type);
      expect(
          t.widget<Text>(tab(type)).style?.fontWeight, FontWeight.w700,
          reason: '$type: not selected');
    }
    FlutterError.onError = previous;
    expect(here, isEmpty);
    expect(find.text('Whey shake'), findsOneWidget);
    await close(t);
  });

  testWidgets('a meal added from the Dinner tab is saved as dinner',
      (t) async {
    await mount(t);
    await tapTab(t, 'dinner');
    await t.tap(find.text('+ Log a meal'));
    await settle(t);
    expect(find.text('Log Meal'), findsOneWidget, reason: 'premise: the sheet');
    await t.tap(find.text('Chicken Breast'));
    await settle(t);
    await t.tap(find.text('Log Chicken Breast'));
    await settle(t);
    final row = server.writes('nutrition_logs').single.row;
    expect((row['food_name'], row['meal_type']), ('Chicken Breast', 'dinner'),
        reason: 'THE defect: saved as a breakfast');
    await close(t);
  });

  testWidgets('POSITIVE CONTROL (old too): from Breakfast, a breakfast',
      (t) async {
    await mount(t);
    await t.tap(find.bySemanticsLabel('Log a meal'));
    await settle(t);
    await t.tap(find.text('Chicken Breast'));
    await settle(t);
    await t.tap(find.text('Log Chicken Breast'));
    await settle(t);
    expect(server.writes('nutrition_logs').single.row['meal_type'],
        'breakfast');
    await close(t);
  });
}
