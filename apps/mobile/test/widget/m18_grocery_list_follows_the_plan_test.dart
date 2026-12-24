import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_nutrition_provider.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/grocery_list_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 18 · AW-8 · "Turn this into a grocery list" opens the list of THIS
// plan.
//
// GroceryListNotifier held one list and did not record which plan it was
// built from, and groceryOutcome showed any held list once a plan existed.
// Build plan A, turn it into a grocery list (list A), go back, "Build a
// different plan" (plan B), and "Turn this into a grocery list" again: "Your
// Grocery List" showed plan A's items with nothing to say so. The notifier
// now records the plan its list was built from; a list built from another
// plan is not shown (the screen offers to build this plan's list), and a
// failed build for the new plan is a failure — not plan A's list kept as if
// it were this one's.
//
// Harness: the real GroceryListScreen on a ProviderContainer with a fake
// AiNutritionService (signed out: _OneMember's owner is null throughout).
// MOCKED. HOW TO SEE IT FAIL: ai_nutrition_provider.dart, grocery_list.dart
// and grocery_list_screen.dart from cplus-run/mission18/before_copies/sweepAW/
// (failfirst/m18_aw8_*.log).

const _planA = 'Mon: oats and eggs';
const _planB = 'Mon: rice and beans';

class _Svc implements AiNutritionService {
  final plans = [_planA, _planB];
  final listAskedFor = <String>[];
  bool failList = false;

  @override
  Future<String> generateMealPlan({
    required int calories,
    required int protein,
    required int carbs,
    required int fat,
    required List<String> dietaryRestrictions,
    required int days,
  }) async =>
      plans.removeAt(0);

  @override
  Future<String> generateGroceryList({required String mealPlan}) async {
    listAskedFor.add(mealPlan);
    if (failList) throw Exception('network');
    return mealPlan == _planA ? 'Dairy:\n- Eggs, 12' : 'Pantry:\n- Rice, 1 kg';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  late _Svc svc;
  late ProviderContainer c;

  setUp(() {
    svc = _Svc();
    setFailureSink((_) {});
    c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(null),
      aiNutritionServiceProvider.overrideWithValue(svc),
    ]);
    c.listen(mealPlanNotifierProvider, (_, __) {});
    c.listen(groceryListNotifierProvider, (_, __) {});
  });
  tearDown(() {
    c.dispose();
    resetFailureSink();
  });

  Future<void> buildPlan() =>
      c.read(mealPlanNotifierProvider.notifier).generateMealPlan(
          calories: 1800,
          protein: 140,
          carbs: 180,
          fat: 60,
          restrictions: const [],
          days: 7);

  Future<void> show(WidgetTester t) async {
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: GroceryListScreen()),
    ));
    await t.pumpAndSettle();
  }

  testWidgets(
      'after a different plan, the old plan\'s list is not shown; '
      'building it uses the new plan', (t) async {
    await t.runAsync(() async {
      await buildPlan();
      await c
          .read(groceryListNotifierProvider.notifier)
          .generateGroceryList(_planA);
      await buildPlan();
    });
    expect(c.read(mealPlanNotifierProvider).content, _planB, reason: 'premise');
    await show(t);
    expect(find.textContaining('Eggs'), findsNothing,
        reason: 'THE defect: plan A\'s list shown for plan B');
    expect(find.text('Ready to generate your list'), findsOneWidget);

    await t.tap(find.text('Generate Grocery List'));
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pumpAndSettle();
    expect(svc.listAskedFor.last, _planB);
    expect(find.textContaining('Rice'), findsWidgets);
  });

  testWidgets(
      'a failed build for the new plan is a failure — not the old '
      'plan\'s list kept', (t) async {
    await t.runAsync(() async {
      await buildPlan();
      await c
          .read(groceryListNotifierProvider.notifier)
          .generateGroceryList(_planA);
      await buildPlan();
      svc.failList = true;
      await c
          .read(groceryListNotifierProvider.notifier)
          .generateGroceryList(_planB);
    });
    await show(t);
    expect(find.textContaining('Eggs'), findsNothing,
        reason: 'THE defect: plan A\'s list kept as plan B\'s');
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('control: the same plan keeps its list', (t) async {
    await t.runAsync(() async {
      await buildPlan();
      await c
          .read(groceryListNotifierProvider.notifier)
          .generateGroceryList(_planA);
    });
    await show(t);
    expect(find.text('Your Grocery List'), findsOneWidget);
    expect(find.textContaining('Eggs'), findsWidgets);
  });

  testWidgets(
      'control: a failed REBUILD of the same plan keeps its list, '
      'said', (t) async {
    await t.runAsync(() async {
      await buildPlan();
      await c
          .read(groceryListNotifierProvider.notifier)
          .generateGroceryList(_planA);
      svc.failList = true;
      await c
          .read(groceryListNotifierProvider.notifier)
          .generateGroceryList(_planA);
    });
    await show(t);
    expect(find.textContaining('Eggs'), findsWidgets);
    expect(find.textContaining("Couldn't load a new list"), findsOneWidget);
  });
}
