import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 23 · P3 · E-13 (category-1 part only) · the Nutrition overview's
// meal tile and macro bars on edge values.
//
// * `food_name` is NOT NULL but may be empty (migration 012 has no length
//   check): the tile's initial was `(name ?? 'F')[0]`, a RangeError on '' —
//   the whole tile failed to build. It now falls back to 'F', as for null.
// * A coach plan may set a macro target of 0 (no CHECK on
//   client_nutrition_plans): the bar was `(value / goal).clamp(0, 1)`, NaN for
//   0 / 0 and a FULL bar for any intake over a 0 target. A target <= 0 now
//   draws an empty bar (0).
// The meal-type label under the name is not changed (P6 OD-22).
//
// Harness as m18_nutrition_overview_rounds_test.dart: the real screen and
// service over a fake PostgREST (MemberSwitchServer). MOCKED.
// HOW TO SEE IT FAIL: nutrition_screen.dart as it was before this item
// (p3_impl/NU/logs/E-13_before.log).

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  void seed({required String foodName, required Map<String, Object?> plan}) {
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {
        memberA: [
          {
            'id': 'log-1',
            'user_id': memberA,
            'food_name': foodName,
            'meal_type': 'breakfast',
            'calories': 300,
            'protein': 30,
            'carbs': 0,
            'fat': 10,
            'logged_at': DateTime.now().toUtc().toIso8601String(),
          }
        ],
      },
      'client_nutrition_plans': {
        memberA: [plan],
      },
    });
  }

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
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
        const ProviderScope(child: MaterialApp(home: NutritionScreen())));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  const plan = {
    'calories_target': 2000,
    'protein_g': 120,
    'carbs_g': 200,
    'fat_g': 60,
  };

  testWidgets('a meal with an empty name draws, with the initial "F"',
      (t) async {
    seed(foodName: '', plan: plan);
    await mount(t);
    expect(t.takeException(), isNull,
        reason: "THE defect: ''[0] threw a RangeError building the tile");
    expect(find.text('300 kcal'), findsOneWidget,
        reason: 'the meal row is drawn');
    expect(find.text('F'), findsOneWidget,
        reason: 'the same fallback initial as a meal with no name');
    expect(find.text('breakfast'), findsOneWidget,
        reason: 'the meal-type label is unchanged (OD-22)');
    await close(t);
  });

  testWidgets('control: a named meal keeps its own initial', (t) async {
    seed(foodName: 'Oats', plan: plan);
    await mount(t);
    expect(t.takeException(), isNull);
    expect(find.text('O'), findsOneWidget);
    expect(find.text('Oats'), findsOneWidget);
    await close(t);
  });

  testWidgets('a target of 0 draws an empty bar, not NaN or a full one',
      (t) async {
    seed(foodName: 'Oats', plan: {
      'calories_target': 2000,
      'protein_g': 0, // 30 g eaten over a 0 target: was a FULL bar
      'carbs_g': 0, // 0 g over 0: was NaN
      'fat_g': 60, // control: 10 / 60
    });
    await mount(t);
    expect(t.takeException(), isNull);
    final bars = t
        .widgetList<LinearProgressIndicator>(
            find.byType(LinearProgressIndicator))
        .map((b) => b.value)
        .toList();
    expect(bars, hasLength(3), reason: 'premise: protein, carbs, fat');
    expect(bars[0], 0.0,
        reason: 'THE defect: 30 g over a 0 target drew a full bar (1.0)');
    expect(bars[1], 0.0, reason: 'THE defect: 0 / 0 gave the bar NaN');
    expect(bars[2], closeTo(10 / 60, 1e-9),
        reason: 'control: a real target is unchanged');
    expect(find.text('30 / 0g'), findsOneWidget,
        reason: 'the figures are unchanged');
    expect(reported, isEmpty);
    await close(t);
  });
}
