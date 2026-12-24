import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_nutrition_provider.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_text.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/meal_plan.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/meal_plan_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';

// M18 AW-6 · the AI Meal Planner starts its sliders at its own 1800 kcal /
// 140 / 180 / 60 and replaces them with the member's targets when those
// arrive. When the targets FAILED to load, or before they arrived, it showed
// the invented figures under "Set Your Targets" and Generate sent them to the
// AI as the member's own: the failure `nutritionGoalsProvider` throws so that
// "the screens show that the targets could not be loaded". Now: the failure is
// said (with Try again) and Generate waits for the member's targets.
//
// M18 AW-7 · the sliders took the coach's targets with no range check: a keto
// plan (carbs 30 g, fat 160 g) broke the Slider's assertion (a red screen in
// debug, the thumb off the track in release). The thumb is kept on the track;
// the figure shown (and sent) is still the member's own (OD-M18-81).

class _Idle extends MealPlanNotifier {
  _Idle([AiText start = const AiText.idle()]) : super(_NullService()) {
    state = start;
  }
}

// M18 · FT-10: records what Generate would send, and never reaches the AI.
class _Recording extends MealPlanNotifier {
  _Recording() : super(_NullService()) {
    state = const AiText.idle();
  }
  final sent = <Map<String, int>>[];
  @override
  Future<void> generateMealPlan({
    required int calories,
    required int protein,
    required int carbs,
    required int fat,
    required List<String> restrictions,
    required int days,
  }) async {
    sent.add(
        {'calories': calories, 'protein': protein, 'carbs': carbs, 'fat': fat});
  }
}

class _NullService implements AiNutritionService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('the service must not be reached');
}

Future<void> _pump(WidgetTester t, Future<Map<String, double>> Function() goals,
    {MealPlanNotifier Function()? plan}) async {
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
      mealPlanNotifierProvider.overrideWith((ref) => plan?.call() ?? _Idle()),
      nutritionGoalsProvider.overrideWith((ref) => goals()),
    ],
    child: MaterialApp.router(routerConfig: router),
  ));
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

ElevatedButton _generate(WidgetTester t) =>
    t.widget<ElevatedButton>(find.ancestor(
        of: find.text('Generate Meal Plan'),
        matching: find.byType(ElevatedButton)));

void main() {
  testWidgets('AW-6 targets failed: said, no invented figures, no Generate',
      (t) async {
    await _pump(t, () async => throw const SocketException('offline'));
    expect(find.text('1800 kcal'), findsNothing,
        reason: 'THE defect: invented targets shown as the member\'s');
    expect(find.textContaining("Couldn't load your targets"), findsOneWidget);
    expect(_generate(t).onPressed, isNull,
        reason: 'it would send 1800/140/180/60 as the member\'s targets');
  });

  testWidgets('AW-6 targets still reading: no invented figures, no Generate',
      (t) async {
    final never = Completer<Map<String, double>>();
    await _pump(t, () => never.future);
    expect(find.text('1800 kcal'), findsNothing);
    expect(_generate(t).onPressed, isNull);
  });

  // M18 · FT-10: AW-6 holds all three build controls, not only Generate.
  testWidgets('AW-6 targets failed: "try again" after a failed plan waits too',
      (t) async {
    await _pump(t, () async => throw const SocketException('offline'),
        plan: () => _Idle(const AiText.failed()));
    final again = t.widget<OutlinedButton>(find.ancestor(
        of: find.text(mealPlanTryAgainLabel),
        matching: find.byType(OutlinedButton)));
    expect(again.onPressed, isNull);
  });

  testWidgets('AW-6 targets failed: "a different plan" under a plan waits too',
      (t) async {
    await _pump(t, () async => throw const SocketException('offline'),
        plan: () => _Idle(const AiText.ready('Day 1: oats')));
    final rebuild = t.widget<TextButton>(find.ancestor(
        of: find.text(mealPlanRebuildLabel),
        matching: find.byType(TextButton)));
    expect(rebuild.onPressed, isNull);
  });

  testWidgets('control: the member\'s targets are shown and Generate is live',
      (t) async {
    await _pump(
        t,
        () async =>
            {'calories': 1500, 'protein': 160, 'carbs': 150, 'fat': 50});
    expect(find.text('1500 kcal'), findsOneWidget);
    expect(find.text('160 g'), findsOneWidget);
    expect(_generate(t).onPressed, isNotNull);
  });

  testWidgets('AW-7 targets outside the sliders\' ranges do not break them',
      (t) async {
    await _pump(
        t,
        () async =>
            {'calories': 3400, 'protein': 150, 'carbs': 30, 'fat': 160});
    expect(t.takeException(), isNull,
        reason: 'THE defect: "Value 30.0 is not between minimum 50.0 and '
            'maximum 400.0"');
    // The member's own figures, not the track's ends.
    expect(find.text('3400 kcal'), findsOneWidget);
    expect(find.text('30 g'), findsOneWidget);
    expect(find.text('160 g'), findsOneWidget);
  });

  // M18 · FT-10: and Generate sends the member's own figures, not the
  // track's ends.
  testWidgets('AW-7 Generate sends the member\'s own out-of-range targets',
      (t) async {
    final rec = _Recording();
    await _pump(t,
        () async => {'calories': 3400, 'protein': 150, 'carbs': 30, 'fat': 160},
        plan: () => rec);
    await t.tap(find.text('Generate Meal Plan'));
    await t.pump();
    expect(rec.sent, [
      {'calories': 3400, 'protein': 150, 'carbs': 30, 'fat': 160}
    ]);
  });
}
