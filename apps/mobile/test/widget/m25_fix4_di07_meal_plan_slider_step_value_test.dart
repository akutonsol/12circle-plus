import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_nutrition_provider.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_text.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/meal_plan_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

// Mission 25 · FIX4 · M25-DI-07 (item4 REVIEW_ITEM4_DATA_INTEGRITY): W6's
// EA-I4-09 formatter on the AI meal plan's target sliders announced a step
// with `v.round()`, but the step is stored as `v.toInt()` (the screen's
// `onChanged`) and drawn as `value.toInt()`. A screen reader's increase and
// decrease hand the formatter and `onChanged` the same lerped value, so where
// that is just under a whole number (protein 190 g, one step down:
// 179.99999999999997) it said "180 g" while 179 was stored and drawn; and a
// half step (carbs, 17.5 g a step) said one more than was stored.
//
// Now the formatter takes `.toInt()`, as the label and the stored value do.
// The member's own figure (an int) is said as before.
//
// Harness: m25_w6_ea09_slider_semantic_values_test's meal plan (the real
// screen; the plan service is never reached). The steps are Flutter's own
// semantic increase/decrease (5% of the track on the test platform). MOCKED.
// HOW TO SEE IT FAIL: meal_plan_screen.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/DI-07_before.log).

/// The slider's own semantics node (m25_w6_ea09's `_slider`).
SemanticsNode _node(WidgetTester t, int at) => t.getSemantics(find.descendant(
    of: find.byType(Slider).at(at),
    matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')));

class _Idle extends MealPlanNotifier {
  _Idle() : super(_NullService()) {
    state = const AiText.idle();
  }
}

class _NullService implements AiNutritionService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('the service must not be reached');
}

void main() {
  Future<void> pump(WidgetTester t, Map<String, double> goals) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 2400);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/meal-plan', routes: [
      GoRoute(path: '/meal-plan', builder: (_, __) => const MealPlanScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        mealPlanNotifierProvider.overrideWith((ref) => _Idle()),
        nutritionGoalsProvider.overrideWith((ref) async => goals),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> act(WidgetTester t, int at, SemanticsAction a) async {
    final n = _node(t, at);
    n.owner!.performAction(n.id, a);
    await t.pump();
  }

  testWidgets(
      'THE defect: protein 190 g, one step down (179.99999999999997) — it '
      'says "179 g", the value then stored and drawn', (t) async {
    final handle = t.ensureSemantics();
    await pump(t, {'calories': 2000, 'protein': 190, 'carbs': 220, 'fat': 70});
    expect(find.text('190 g'), findsOneWidget, reason: 'premise: drawn');
    expect(_node(t, 1).getSemanticsData().value, '190 g',
        reason: "premise: the member's own figure");
    expect(_node(t, 1).getSemanticsData().decreasedValue, '179 g',
        reason: 'THE defect: "180 g" was said for the step');
    await act(t, 1, SemanticsAction.decrease);
    expect(find.text('179 g'), findsOneWidget,
        reason: 'what the step stored (toInt) and the screen draws');
    expect(_node(t, 1).getSemanticsData().value, '179 g');
    handle.dispose();
  });

  testWidgets(
      'a half step (carbs 220 g, one step up: 237.5) says "237 g", as stored '
      'and drawn', (t) async {
    final handle = t.ensureSemantics();
    await pump(t, {'calories': 2000, 'protein': 150, 'carbs': 220, 'fat': 70});
    expect(_node(t, 2).getSemanticsData().increasedValue, '237 g',
        reason: 'THE defect: "238 g" was said for the step');
    await act(t, 2, SemanticsAction.increase);
    expect(find.text('237 g'), findsOneWidget);
    expect(_node(t, 2).getSemanticsData().value, '237 g');
    handle.dispose();
  });

  testWidgets(
      "control: the member's own figures are said as drawn, on and off the "
      'track', (t) async {
    final handle = t.ensureSemantics();
    await pump(t, {'calories': 3500, 'protein': 150, 'carbs': 220, 'fat': 70});
    expect([for (var i = 0; i < 4; i++) _node(t, i).getSemanticsData().value],
        ['3500 kcal', '150 g', '220 g', '70 g']);
    handle.dispose();
  });
}
