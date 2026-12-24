import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// M18 · review S12-3 (NP-3's siblings). The Nutrition overview cut the day's
// kcal and macros down (`toInt`), while Meals rounds them (NP-3): a 379.6 kcal
// breakfast read "380 kcal" on Meals and "379" here. The real screen and
// service over a fake PostgREST (MemberSwitchServer).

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
            'id': 'log-1',
            'user_id': memberA,
            'food_name': 'Oats',
            'meal_type': 'breakfast',
            'calories': 379.6,
            'protein': 30.6,
            'carbs': 40.6,
            'fat': 10.6,
            'logged_at': DateTime.now().toUtc().toIso8601String(),
          }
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
        const ProviderScope(child: MaterialApp(home: NutritionScreen())));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('the calorie card and macro bars round the day', (t) async {
    await mount(t);
    expect(find.text('Oats'), findsWidgets, reason: 'premise: the meal read');
    expect(find.text('380'), findsOneWidget,
        reason: 'THE defect: 379.6 kcal read "379"');
    expect(find.text('380 / 2000 kcal'), findsOneWidget);
    expect(find.text('31 / 120g'), findsOneWidget);
    expect(find.text('41 / 200g'), findsOneWidget);
    expect(find.text('11 / 60g'), findsOneWidget);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets("today's meal row rounds its figures", (t) async {
    await mount(t);
    expect(find.text('380 kcal'), findsOneWidget,
        reason: 'THE defect: the row read "379 kcal"');
    expect(find.text('P: 31g'), findsOneWidget);
    await close(t);
  });
}
