import 'package:circle_fitness/features/nutrition/data/models/food_model.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · CN-2 · a failed meal log threw the chosen food away.
//
// Picking a food opens its detail (servings slider, "Log <food>"). When the
// save failed the sheet said "Could not log meal." and dropped back to the
// list: the food, and the servings set for it, were gone, and the member had
// to search for it again. Nothing was logged, so now the food and its
// servings stay, and Log is one tap again. A save that works still leaves
// the detail (control). The AI-scan path already kept its result (its
// `_save` clears nothing) and is unchanged.
//
// Harness as add_meal_double_submit_test.dart (an injected service). MOCKED.
// HOW TO SEE IT FAIL: meals_dashboard_screen.dart from
// cplus-run/mission17/before_copies/cn2/ (failfirst/m17_cn2_prefix.log).

class _Nutrition implements NutritionService {
  _Nutrition({required this.failures});
  int failures;
  final logged = <double>[];

  static final food = Food(
      id: 'f1',
      name: 'QAX Oats',
      brand: '',
      calories: 150,
      protein: 5,
      carbs: 27,
      fat: 3,
      fiber: 4,
      sugar: 1,
      servingSize: 40,
      servingUnit: 'g');

  @override
  List<Food> getSampleFoods() => [food];
  @override
  List<Food> searchFoods(String query) => [food];

  @override
  Future<void> logMeal({
    required String mealType,
    required String foodName,
    required double calories,
    required double protein,
    required double carbs,
    required double fat,
    required double servingSize,
    required String servingUnit,
  }) async {
    if (failures > 0) {
      failures--;
      throw Exception('offline');
    }
    logged.add(calories);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<_Nutrition> openDetail(WidgetTester t, {required int failures}) async {
    // 500 wide, as the other meal-sheet tests: the detail's Servings row
    // overflows narrower in the test font — CN-11, its own item and test.
    t.view
      ..physicalSize = const Size(500, 1600)
      ..devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final svc = _Nutrition(failures: failures);
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(body: AddMealSheet(onLogged: () {}, service: svc)),
      ),
    ));
    await t.pumpAndSettle();
    await t.tap(find.text('QAX Oats').first);
    await t.pumpAndSettle();
    expect(find.text('Log QAX Oats'), findsOneWidget,
        reason: 'premise: the detail');
    // Two servings.
    t.widget<Slider>(find.byType(Slider)).onChanged!(2.0);
    await t.pump();
    expect(find.text('2.0'), findsOneWidget, reason: 'premise: two servings');
    return svc;
  }

  testWidgets('a failed log keeps the food and its servings; Log works again',
      (t) async {
    final svc = await openDetail(t, failures: 1);
    await t.tap(find.text('Log QAX Oats'));
    await t.pump();
    await t.pump();
    expect(find.text('Could not log meal.'), findsOneWidget, reason: 'premise');
    expect(svc.logged, isEmpty, reason: 'premise: nothing was logged');
    expect(find.text('Log QAX Oats'), findsOneWidget,
        reason: 'THE defect: the food was thrown away; the list was back');
    expect(find.text('2.0'), findsOneWidget, reason: 'the servings are kept');

    await t.tap(find.text('Log QAX Oats'));
    await t.pump();
    await t.pump();
    expect(svc.logged, [300], reason: 'two servings of 150 kcal, logged once');
  });

  testWidgets('control: a log that works leaves the detail', (t) async {
    final svc = await openDetail(t, failures: 0);
    await t.tap(find.text('Log QAX Oats'));
    await t.pump();
    await t.pump();
    expect(svc.logged, [300]);
    expect(find.text('Log QAX Oats'), findsNothing);
    expect(find.text('Could not log meal.'), findsNothing);
  });
}
