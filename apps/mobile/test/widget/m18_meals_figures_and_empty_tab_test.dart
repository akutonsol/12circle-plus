import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/domain/meal_row.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// M18 · NP-3 and NP-4 (sweep NUTRITION_PROGRESS_DEEP).
//
// NP-3: the Meals header's calorie figure and macro rows cut the day's totals
// down (`toInt`) while each meal row rounds (`mealCalories`, pinned at
// 379.6 → '380' by test/unit/meal_row_test.dart). One 379.6 kcal meal read
// "380" in its row and "379" in the ring on the same screen.
//
// NP-4: the empty state built its plural by appending "s": the Lunch tab read
// "No lunchs logged".
//
// HOW TO SEE IT FAIL: restore lib/features/nutrition/presentation/
// meals_dashboard_screen.dart from cplus-run/mission18/before_copies/np3_np4/.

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
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {
        memberA: [
          {
            'id': 'meal-1',
            'user_id': memberA,
            'meal_type': 'breakfast',
            'food_name': 'Porridge',
            'calories': 379.6,
            'protein': 10.6,
            'carbs': 50.2,
            'fat': 7.7,
            'amount_g': 100,
            'serving_unit': 'g',
            'logged_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
      },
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

  Future<void> mount(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(900, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: MealsDashboardScreen())));
    await settle(t);
    expect(find.text('Porridge'), findsOneWidget, reason: 'premise');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('NP-3: the header rounds the day as the meal row does',
      (t) async {
    await mount(t);
    expect(find.text('380'), findsNWidgets(2),
        reason: 'THE defect: the row says 380 and the ring 379');
    expect(find.text('379'), findsNothing);
    expect(find.text('11/120g'), findsOneWidget,
        reason: 'THE defect: 10.6 g protein shown as 10');
    expect(find.text('50/200g'), findsOneWidget, reason: 'control: 50.2 → 50');
    expect(find.text('8/60g'), findsOneWidget,
        reason: 'THE defect: 7.7 g fat shown as 7');
    await close(t);
  });

  testWidgets('NP-4: an empty Lunch tab says "lunches"', (t) async {
    await mount(t);
    final lunch = find.text(mealTypeLabel('lunch')!);
    await t.ensureVisible(lunch);
    await t.pump();
    await t.tap(lunch);
    await settle(t, 3);
    expect(find.textContaining('lunchs'), findsNothing,
        reason: 'THE defect: "No lunchs logged"');
    expect(find.text('No lunches logged'), findsOneWidget);
    await close(t);
  });

  testWidgets('NP-11: the meal tabs are buttons and say which is shown',
      (t) async {
    final h = t.ensureSemantics();
    await mount(t);
    final lunch = find.text(mealTypeLabel('lunch')!);
    await t.ensureVisible(lunch);
    await t.tap(lunch);
    await settle(t, 3);
    SemanticsData tab(String type) => t
        .getSemantics(find.text(mealTypeLabel(type)!).first)
        .getSemanticsData();
    expect(tab('lunch').flagsCollection.isButton, isTrue,
        reason: 'THE defect: "Lunch" with no hint it is a tab');
    expect(tab('lunch').flagsCollection.isSelected, Tristate.isTrue);
    expect(tab('dinner').flagsCollection.isSelected, isNot(Tristate.none));
    expect(tab('dinner').flagsCollection.isSelected, Tristate.isFalse);
    await close(t);
    h.dispose();
  });

  testWidgets('control: an empty Dinner tab still says "dinners"', (t) async {
    await mount(t);
    final dinner = find.text(mealTypeLabel('dinner')!);
    await t.ensureVisible(dinner);
    await t.pump();
    await t.tap(dinner);
    await settle(t, 3);
    expect(find.text('No dinners logged'), findsOneWidget);
    await close(t);
  });
}
