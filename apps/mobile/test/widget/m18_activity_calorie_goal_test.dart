import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/activity/presentation/activity_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/activity_server.dart';
import '../support/fit_matrix.dart';
import '../support/two_member_postgrest.dart';

// M18 · NP-2 (sweep NUTRITION_PROGRESS_DEEP). The Activity tab's calorie card
// had `const goal = 2000`: a client whose coach set 1,500 kcal read
// "Goal: 2000 kcal" there (and "x / 1500" on Meals), with the bar filled
// against 2000. `nutritionGoalsProvider`'s own doc names this exact symptom
// ("a client whose coach set 1500 kcal … was shown 'x / 2000 kcal'") as a
// defect. The card now reads the member's goals; with no plan the provider's
// default (2000) is unchanged; a goal that could not be read is a dash, never
// 2000.
//
// HOW TO SEE IT FAIL: restore lib/features/activity/presentation/
// activity_screen.dart from cplus-run/mission18/before_copies/np2/.

const _totals = {
  'calories': 1200.0,
  'protein': 90.0,
  'carbs': 150.0,
  'fat': 40.0
};
const _plan = {
  'calories': 1500.0,
  'protein': 160.0,
  'carbs': 140.0,
  'fat': 50.0
};

void main() {
  late ActivityServer server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ActivityServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> show(
      WidgetTester t, Future<Map<String, double>> Function() goals,
      {Map<String, double> totals = _totals,
      String calories = '1200',
      Future<Map<String, double>> Function(Ref)? goalsOf}) async {
    fitWindow(t, 430, 9000, 1);
    t.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final c = ProviderContainer(overrides: [
      currentFirstNameProvider.overrideWithValue('Sam'),
      confirmedCurrentProfileProvider.overrideWithValue(null),
      tableTickerProvider.overrideWith((ref, table) => Stream.value(0)),
      liveGroupsProvider.overrideWith((ref) async => const []),
      assignedCoachProvider.overrideWith((ref) async => null),
      todayNutritionProvider.overrideWith((ref) async => totals),
      nutritionGoalsProvider
          .overrideWith((ref) => goalsOf?.call(ref) ?? goals()),
      monthScoresProvider.overrideWith((ref) async => const []),
      weekScoresProvider.overrideWith((ref) async => const []),
      assignedWorkoutsProvider.overrideWith((ref) async => const []),
      liveChallengesProvider.overrideWith((ref) async => const []),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: ActivityScreen())));
    await settle(t);
    expect(find.text(calories), findsOneWidget,
        reason: "premise: today's calories on the card");
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// The calorie card's bar (the card holding "Goal: … kcal").
  double? cardBar(WidgetTester t) {
    final card = find.ancestor(
        of: find.textContaining(RegExp(r'^Goal: .* kcal$')),
        matching: find.byType(Column));
    return t
        .widget<LinearProgressIndicator>(find
            .descendant(
                of: card.first, matching: find.byType(LinearProgressIndicator))
            .first)
        .value;
  }

  testWidgets("the coach's 1500 kcal is the card's goal, and its bar's",
      (t) async {
    await show(t, () async => _plan);
    expect(find.text('Goal: 1500 kcal'), findsOneWidget,
        reason: 'THE defect: "Goal: 2000 kcal" against a 1500 plan');
    expect(find.text('Goal: 2000 kcal'), findsNothing);
    expect(cardBar(t), closeTo(1200 / 1500, 1e-9),
        reason: 'THE defect: the bar was filled against 2000');
    await close(t);
  });

  testWidgets(
      "review S12-3: the card and today's macros round the day, as Meals does",
      (t) async {
    // 379.6 kcal is "380" in each Meals row and header (NP-3); here it read
    // "379", and 30.6 g of protein "30g".
    await show(t, () async => _plan,
        totals: const {
          'calories': 379.6,
          'protein': 30.6,
          'carbs': 40.6,
          'fat': 10.6
        },
        calories: '380');
    expect(find.text('380 kcal'), findsOneWidget);
    expect(find.text('31g'), findsOneWidget);
    expect(find.text('41g'), findsOneWidget);
    expect(find.text('11g'), findsOneWidget);
    await close(t);
  });

  testWidgets(
      "review S12-4: B signed in, B's goals pending: a dash, not A's 1500; "
      "then B's own", (t) async {
    final bHold = Completer<void>();
    await show(t, () async => _plan, goalsOf: (ref) async {
      final uid = ref.watch(currentUserProvider.select((u) => u?.id));
      if (uid == memberB) {
        await bHold.future;
        return {..._plan, 'calories': 1800.0};
      }
      return _plan;
    });
    expect(find.text('Goal: 1500 kcal'), findsOneWidget,
        reason: "premise: A's");

    await t.runAsync(() => signInAs(memberB));
    await settle(t);
    expect(find.text('Goal: 1500 kcal'), findsNothing,
        reason: "A's goal drawn as B's while B's is read");
    expect(find.text('Goal: — kcal'), findsOneWidget);

    bHold.complete();
    await settle(t);
    expect(find.text('Goal: 1800 kcal'), findsOneWidget);
    await close(t);
  });

  testWidgets('goals that could not be read: a dash and an empty bar, not 2000',
      (t) async {
    await show(t, () async => throw StateError('SECRET goals read'));
    expect(find.text('Goal: 2000 kcal'), findsNothing,
        reason: 'THE defect: an unread goal drawn as 2000');
    expect(find.text('Goal: — kcal'), findsOneWidget);
    expect(cardBar(t), 0.0);
    await close(t);
  });

  testWidgets('control: no plan assigned keeps the default 2000', (t) async {
    await show(
        t,
        () async => const {
              'calories': 2000.0,
              'protein': 120.0,
              'carbs': 220.0,
              'fat': 65.0
            });
    expect(find.text('Goal: 2000 kcal'), findsOneWidget);
    expect(cardBar(t), closeTo(1200 / 2000, 1e-9));
    await close(t);
  });
}
