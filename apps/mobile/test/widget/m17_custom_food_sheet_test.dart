import 'package:circle_fitness/features/nutrition/data/models/food_model.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · Add Meal → Add Custom Food.
//
//  * CN-3 · a blank name: "Add to List" did nothing and said nothing. The
//    sheet now says "Enter the food name." (the sheet's own way of saying a
//    value is missing) and still saves nothing.
//  * CN-4 · after a food was added the list was reset to EVERY sample food,
//    under the query still in the search box ("granola" over Oats and
//    Banana). It keeps what the search found, and the new food is listed last.
//  * CN-12 · the row says 'Add "granola" manually' and opened the sheet with
//    the name blank. The name is now what the row offered; an empty search
//    still opens it blank (control).
//
// Harness as m17_meal_log_failure_keeps_food_test.dart (an injected service).
// MOCKED. HOW TO SEE IT FAIL: meals_dashboard_screen.dart from
// cplus-run/mission17/before_copies/cn3/ (failfirst/m17_cn3_prefix.log).

class _Nutrition implements NutritionService {
  final custom = <Food>[];

  static Food _food(String id, String name) => Food(
      id: id,
      name: name,
      brand: 'Generic',
      calories: 100,
      protein: 5,
      carbs: 10,
      fat: 2,
      fiber: 1,
      sugar: 1,
      servingSize: 100,
      servingUnit: 'g');

  @override
  List<Food> getSampleFoods() =>
      [_food('1', 'QAX Oats'), _food('2', 'QAX Banana'), ...custom];
  @override
  List<Food> searchFoods(String query) => getSampleFoods()
      .where((f) => f.name.toLowerCase().contains(query.toLowerCase()))
      .toList();
  @override
  Future<List<Food>> searchFoodsCached(String query) async => const [];
  @override
  Future<List<Food>> searchFoodsOnline(String query) async => const [];
  @override
  void addCustomFood(Food food) => custom.add(food);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<_Nutrition> open(WidgetTester t) async {
    t.view
      ..physicalSize = const Size(500, 1600)
      ..devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final svc = _Nutrition();
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(body: AddMealSheet(onLogged: () {}, service: svc)),
      ),
    ));
    await t.pumpAndSettle();
    return svc;
  }

  Future<void> search(WidgetTester t, String q) async {
    await t.enterText(find.byType(TextField), q);
    await t.pump(const Duration(milliseconds: 400)); // the debounce
    await t.pumpAndSettle();
  }

  TextField field(WidgetTester t, String hint) => t
      .widgetList<TextField>(find.byType(TextField))
      .singleWhere((f) => f.decoration?.hintText == hint);

  Future<void> addToList(WidgetTester t) async {
    await t.tap(find.text('Add to List'));
    await t.pumpAndSettle();
  }

  group('CN-3 · a blank name', () {
    testWidgets('is said, and nothing is added', (t) async {
      final svc = await open(t);
      await t.tap(find.text('Add custom food'));
      await t.pumpAndSettle();
      expect(find.text('Add Custom Food'), findsOneWidget, reason: 'premise');
      await addToList(t);
      expect(find.text('Add Custom Food'), findsOneWidget, reason: 'it stays');
      expect(svc.custom, isEmpty);
      expect(find.text('Enter the food name.'), findsOneWidget,
          reason: 'THE defect: Add to List did nothing and said nothing');
    });

    testWidgets('control: a name given is added and the sheet closes',
        (t) async {
      final svc = await open(t);
      await t.tap(find.text('Add custom food'));
      await t.pumpAndSettle();
      field(t, 'Food name').controller!.text = 'QAX Granola';
      await addToList(t);
      expect(find.text('Add Custom Food'), findsNothing);
      expect(find.text('Enter the food name.'), findsNothing);
      expect(svc.custom.map((f) => f.name), ['QAX Granola']);
    });
  });

  group('CN-4 · after adding a food under a search', () {
    testWidgets('the list keeps what the search found, plus the new food',
        (t) async {
      await open(t);
      await search(t, 'granola');
      expect(find.text('QAX Oats'), findsNothing, reason: 'premise: no match');
      await t.tap(find.textContaining('manually'));
      await t.pumpAndSettle();
      field(t, 'Food name').controller!.text = 'QAX Granola';
      await addToList(t);
      expect(find.text('QAX Granola'), findsOneWidget, reason: 'listed');
      expect(find.text('QAX Oats'), findsNothing,
          reason: 'THE defect: every sample food came back under "granola"');
      expect(find.text('QAX Banana'), findsNothing, reason: 'THE defect');
      expect(t.widget<TextField>(find.byType(TextField)).controller!.text,
          'granola',
          reason: 'the query is still there');
    });

    testWidgets('control: with no search, every food and the new one',
        (t) async {
      await open(t);
      await t.tap(find.text('Add custom food'));
      await t.pumpAndSettle();
      field(t, 'Food name').controller!.text = 'QAX Granola';
      await addToList(t);
      for (final name in ['QAX Oats', 'QAX Banana', 'QAX Granola']) {
        expect(find.text(name), findsOneWidget, reason: name);
      }
    });
  });

  group('CN-12 · the row\'s name', () {
    testWidgets('\'Add "granola bar" manually\' opens with that name',
        (t) async {
      await open(t);
      await search(t, 'granola bar ');
      await t.tap(find.textContaining('manually'));
      await t.pumpAndSettle();
      expect(field(t, 'Food name').controller!.text, 'granola bar',
          reason: 'THE defect: the row named a food; the sheet opened blank');
    });

    testWidgets('control: with no search it opens blank', (t) async {
      await open(t);
      await t.tap(find.text('Add custom food'));
      await t.pumpAndSettle();
      expect(field(t, 'Food name').controller!.text, '');
    });
  });
}
