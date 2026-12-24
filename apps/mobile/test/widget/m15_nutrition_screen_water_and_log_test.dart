// M15 · the Nutrition screen shows no water nobody drank, and one Log is one
// meal.
//
//  * Its water card began every visit at "3 / 8 glasses" (`_firstGlasses = 3`)
//    before the member had tapped anything; nothing stores water. The Meals
//    dashboard already starts at none (no_invented_trend_or_water_test).
//  * Its add sheet's `_log` did not check `_saving`: two presses in one frame
//    (before the rebuild disables the button) inserted two nutrition_logs rows,
//    which no screen can edit or delete. The Meals dashboard's sheet has the
//    QAX-COR-05 guard (add_meal_double_submit_test).
//
// HOW TO SEE IT FAIL: copy the pre-M15 nutrition_screen.dart in: both tests
// fail; the POSITIVE CONTROL passes.
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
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
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {memberA: []},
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

  Future<void> mount(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(900, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: NutritionScreen())));
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('the water card starts at none, on the first frame and after',
      (t) async {
    await mount(t);
    expect(find.text('0 / 8 glasses'), findsOneWidget,
        reason: 'THE defect: "3 / 8 glasses" before anything was tapped');
    expect(find.text('3 / 8 glasses'), findsNothing);
    await settle(t);
    expect(find.text('0 / 8 glasses'), findsOneWidget);
    expect(find.text('3 / 8 glasses'), findsNothing);
    await close(t);
  });

  testWidgets('two presses of Log in one frame log one meal', (t) async {
    await mount(t);
    await settle(t);
    await t.tap(find.text('Log Meal'));
    await settle(t);
    await t.tap(find.text('Chicken Breast'));
    await settle(t, 2);
    final log = find.ancestor(
        of: find.text('Log Chicken Breast'),
        matching: find.byType(ElevatedButton));
    final press = t.widget<ElevatedButton>(log).onPressed!;
    press();
    press(); // the same frame: the button is not rebuilt disabled yet
    await settle(t);
    expect(server.writes('nutrition_logs'), hasLength(1),
        reason: 'THE defect: a second row for one meal');
    await close(t);
  });

  testWidgets('POSITIVE CONTROL (old too): one press, one meal', (t) async {
    await mount(t);
    await settle(t);
    await t.tap(find.text('Log Meal'));
    await settle(t);
    await t.tap(find.text('Chicken Breast'));
    await settle(t, 2);
    await t.tap(find.text('Log Chicken Breast'));
    await settle(t);
    final row = server.writes('nutrition_logs').single.row;
    expect((row['food_name'], row['calories']), ('Chicken Breast', 165));
    await close(t);
  });
}
