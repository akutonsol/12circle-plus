import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_nutrition_provider.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_text.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/meal_plan_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:circle_fitness/features/habits/presentation/widgets/habit_card.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'dart:ui' show CheckedState;

import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/owner_harness.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · EA-I4-09 (REVIEW_I4_ERRORS_A11Y §2 I4-09), the four
// B07 sites: a Slider with no semanticFormatterCallback announces its
// position as a percentage of its track ("44%"), not the value the screen
// draws beside it. Each now announces the value it draws, with the screen's
// own expression:
//   * daily check-in sleep   '${value.toStringAsFixed(1)} hrs'
//   * AI meal plan targets   '${value.toInt()} $unit'
//   * Women's Health sheet   '$value/5'
// No new wording; nothing drawn changes. (The other four EA-I4-09 sites are
// in other batches' files.)
//
// The habit card, the fourth B07 site, is NOT changed: its slider sits inside
// the row's Semantics(excludeSemantics: true) (FIT-100's checkbox row), so it
// is not in the semantics tree and says nothing at all, not a percentage. A
// formatter there would never be read. Exposing it is the owner's call (W6
// notes); the last test pins today's tree as an owner-pending premise.
//
// MOCKED: the sleep slider on the real DailyCheckinScreen behind
// support/owned_writes_postgrest.dart (checkin_form_owner_edges_test's
// harness); the meal plan with m18_meal_plan_targets_test's overrides; Women's
// Health with a fake CycleService (m24_i4_ea06's); the habit card alone.
// HOW TO SEE IT FAIL: the four screens from cplus-run/mission25/impl/W6/before/
// (logs/EA-I4-09_before.log).

/// The slider's own semantics node: the one its render object makes (a
/// boundary), not the focus/mouse wrappers' above it, whose value is empty.
SemanticsData _slider(WidgetTester t, [int at = 0]) => t
    .getSemantics(find.descendant(
        of: find.byType(Slider).at(at),
        matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')))
    .getSemanticsData();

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

class _Cycle implements CycleService {
  @override
  Future<Map<String, dynamic>?> getSettings() async => null;
  @override
  Future<void> saveSettings({int? cycleLength, int? periodLength}) async {}
  @override
  Future<List<Map<String, dynamic>>> getPeriods({int limit = 12}) async => [];
  @override
  Future<void> logPeriod({required DateTime start, DateTime? end}) async {}
  @override
  Future<bool> endCurrentPeriod(DateTime end) async => true;
  @override
  Future<void> logSymptoms({
    required DateTime date,
    required List<String> symptoms,
    int? energy,
    int? mood,
    String? flow,
    String? notes,
  }) async {}
  @override
  Future<Map<String, dynamic>?> getSymptomsForDate(DateTime date) async =>
      {'symptoms': <String>[], 'energy': 2, 'mood': 4};
  @override
  Future<List<Map<String, dynamic>>> getRecentSymptoms(
          {int limit = 14}) async =>
      [];
}

void main() {
  late OwnedWritesPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = OwnedWritesPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    await signInAs(memberA);
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  testWidgets(
      'daily check-in: the sleep slider says "7.0 hrs", as drawn (not "44%"); '
      'a step either way is half an hour', (t) async {
    final handle = t.ensureSemantics();
    tallView(t);
    await t.pumpWidget(ProviderScope(
      overrides: [assignedCoachProvider.overrideWith((ref) async => null)],
      child: const MaterialApp(home: DailyCheckinScreen()),
    ));
    await settleReal(t);
    expect(find.text('7.0 hrs'), findsOneWidget, reason: 'premise: drawn');
    final s = _slider(t);
    expect(s.value, '7.0 hrs', reason: 'EA-I4-09: announced as a percentage');
    expect(s.increasedValue, '7.5 hrs');
    expect(s.decreasedValue, '6.5 hrs');
    handle.dispose();
    await closeApp(t);
  });

  group('AI meal plan targets', () {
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

    testWidgets('each slider says its value and unit, as drawn', (t) async {
      final handle = t.ensureSemantics();
      await pump(
          t, {'calories': 2000, 'protein': 150, 'carbs': 220, 'fat': 70});
      expect(find.text('2000 kcal'), findsOneWidget, reason: 'premise: drawn');
      expect([
        for (var i = 0; i < 4; i++) _slider(t, i).value
      ], [
        '2000 kcal',
        '150 g',
        '220 g',
        '70 g'
      ], reason: 'EA-I4-09: announced as a percentage');
      handle.dispose();
    });

    testWidgets(
        "a target off the track (a large athlete's 3500 kcal): it says the "
        'member\'s own figure, as drawn, not the end of the track', (t) async {
      final handle = t.ensureSemantics();
      await pump(
          t, {'calories': 3500, 'protein': 150, 'carbs': 220, 'fat': 70});
      expect(find.text('3500 kcal'), findsOneWidget, reason: 'premise: drawn');
      expect(_slider(t).value, '3500 kcal');
      handle.dispose();
    });
  });

  testWidgets(
      "Women's Health check-in: Energy and Mood say '2/5' and '4/5', as drawn",
      (t) async {
    final handle = t.ensureSemantics();
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(null),
      cycleServiceProvider.overrideWithValue(_Cycle()),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: WomensHealthScreen())));
    await t.pumpAndSettle();
    await t.tap(find.text('Log symptoms'));
    await t.pumpAndSettle();
    expect(find.text('2/5'), findsOneWidget, reason: 'premise: drawn');
    expect([_slider(t, 0).value, _slider(t, 1).value], ['2/5', '4/5'],
        reason: 'EA-I4-09: announced as a percentage');
    expect(_slider(t, 0).increasedValue, '3/5');
    handle.dispose();
  });

  testWidgets(
      'OWNER-PENDING premise, habit card: the slider is not in the semantics '
      "tree at all (the row's Semantics excludes it), so it says nothing — "
      'not a percentage; unchanged here', (t) async {
    final handle = t.ensureSemantics();
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: HabitCard(
                    habit: Habit(
          id: 'h1',
          name: 'Water',
          emoji: '💧',
          category: HabitCategory.nutrition,
          targetValue: 8,
          unit: 'glasses',
          currentStreak: 0,
          longestStreak: 0,
          completedDates: const [],
          isCompletedToday: false,
          currentValue: 3,
        )))),
      ),
    ));
    await t.pumpAndSettle();
    expect(find.text('3 / 8 glasses'), findsOneWidget,
        reason: 'premise: drawn');
    // habit_card.dart: the card is one Semantics(checked:, label:, hint:,
    // excludeSemantics: true) (FIT-100's checkbox row), and the slider is
    // inside it. Whether and how to expose the slider is a structure
    // decision for the owner (W6 notes); this pins today's tree only.
    final s = _slider(t);
    expect(s.value, '', reason: 'premise: no value of its own');
    expect(s.hint, 'Mark as done today',
        reason: "premise: the node above it is the row's checkbox");
    expect(s.flagsCollection.isChecked, isNot(CheckedState.none),
        reason: 'premise: a checkbox row');
    handle.dispose();
  });
}
