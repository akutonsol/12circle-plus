import 'package:circle_fitness/features/nutrition/data/models/food_model.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 17 · CN-11 · the Add Meal sheet's food detail (macro grid, servings
// card, Log button) at 320–430 dp and text 1.0–3.0 (fit matrix, P0-FL-58).
//
// Found while testing CN-2: the servings row — "Servings (40g)" at 16 beside
// the count at 30, spaced apart with no flex — overflowed at 390 dp in the
// test font (cn2/probe_sheet_390.dart.txt). Measuring the sheet found more
// (cn11/cn11_probe_prefix.log, cn11/probe_geometry_320.dart.txt): a food row
// squeezed a long name to 24 px (a letter a line, the row's middle off the
// screen) at 320 dp even at 1×, and to nothing at 2×; at large text the part
// above the list (title, a fixed-height tab bar and chip strip, the search)
// left the list no room; "Add custom food" overflowed. Now: a food row's
// figures go under the name when beside it they would leave it < 96, or past
// 1.3×; past 1.3× the tabs stack, the chips wrap, and the part above the list
// is held to 45% of the sheet and scrolls within it; the servings and
// custom-food labels wrap. At 430 dp 1× nothing moves (the control case of
// the matrix, which passed before).
//
// MOCKED: an injected service (as add_meal_double_submit_test.dart).
// HOW TO SEE IT FAIL: meals_dashboard_screen.dart from
// cplus-run/mission17/before_copies/cn11/ (failfirst/m17_cn11_prefix.log).

class _Nutrition implements NutritionService {
  static final food = Food(
      id: 'f1',
      name: 'Greek Yogurt, Plain, Non-fat',
      brand: '',
      calories: 1150,
      protein: 105,
      carbs: 127,
      fat: 13,
      fiber: 0,
      sugar: 9,
      servingSize: 250,
      servingUnit: 'ml');

  @override
  List<Food> getSampleFoods() => [food];
  @override
  List<Food> searchFoods(String query) => [food];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final w in fitPhones.keys) {
    for (final s in fitScales) {
      testWidgets(
          '$w dp at ${s}x: the food detail fits, text not shrunk, Log '
          'reachable', (t) async {
        fitWindow(t, w, fitPhones[w]!, s);
        final seen = recordOverflows();
        await t.pumpWidget(ProviderScope(
          child: MaterialApp(
            home: Scaffold(
                body: AddMealSheet(onLogged: () {}, service: _Nutrition())),
          ),
        ));
        await t.pumpAndSettle();
        final row = find.text('Greek Yogurt, Plain, Non-fat').first;
        await t.ensureVisible(row);
        await t.pumpAndSettle();
        // Its top, as a person taps it: at 3× in the test font (about twice
        // a real font's width) a long name makes the row taller than the list.
        await t.tapAt(t.getTopLeft(row) + const Offset(4, 4));
        await t.pumpAndSettle();
        final log = find.text('Log Greek Yogurt, Plain, Non-fat');
        expect(log, findsOneWidget, reason: 'premise: the detail');
        expect(overflowsIn(t, seen, find.byType(AddMealSheet)), isEmpty,
            reason: 'THE defect: the food detail overflowed');
        expectTextNotShrunk(t, find.byType(AddMealSheet), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(AddMealSheet));
        await t.ensureVisible(log);
        await t.pumpAndSettle();
        final r = t.getRect(log);
        expect(r.bottom, lessThanOrEqualTo(fitPhones[w]!),
            reason: 'Log on screen');
      });
    }
  }

  testWidgets(
      'control: at 430 dp 1× the figures stay beside the name, the '
      'tabs side by side, the chips in one strip', (t) async {
    fitWindow(t, 430, 932, 1.0);
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
            body: AddMealSheet(onLogged: () {}, service: _Nutrition())),
      ),
    ));
    await t.pumpAndSettle();
    final name = t.getRect(find.text('Greek Yogurt, Plain, Non-fat').first);
    final kcal = t.getRect(find.text('1150 kcal'));
    expect(kcal.left, greaterThanOrEqualTo(name.right),
        reason: 'beside the name');
    expect(kcal.top, lessThan(name.bottom), reason: 'on the same line');
    final search = t.getRect(find.text('Search'));
    final barcode = t.getRect(find.text('Barcode'));
    expect(barcode.top, closeTo(search.top, 0.5), reason: 'tabs side by side');
    expect(
        find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal),
        findsOneWidget,
        reason: 'the chips are still one scrolling strip');
  });

  // M17 · UX-56: the detail's back chevron was an unnamed 30 dp icon. It is
  // "Back" (the design's word, as the app's other back arrows), 44 dp, and
  // goes back to the list.
  testWidgets('the food detail\'s back control is "Back", 44 dp, and goes back',
      (t) async {
    fitWindow(t, 390, 844, 1.0);
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
            body: AddMealSheet(onLogged: () {}, service: _Nutrition())),
      ),
    ));
    await t.pumpAndSettle();
    final row = find.text('Greek Yogurt, Plain, Non-fat').first;
    await t.tap(row);
    await t.pumpAndSettle();
    expect(find.text('Log Greek Yogurt, Plain, Non-fat'), findsOneWidget,
        reason: 'premise: the detail');
    expectNamedButton(t, 'Back');
    await t.tap(find.bySemanticsLabel('Back'));
    await t.pumpAndSettle();
    expect(find.text('Log Greek Yogurt, Plain, Non-fat'), findsNothing,
        reason: 'Back returns to the list');
  });
}
