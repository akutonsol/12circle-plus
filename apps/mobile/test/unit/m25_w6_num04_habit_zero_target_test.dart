import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · NUM-04 (REVIEW_I4_NUMERIC §1), the decision-free part.
//
// * `Habit.progress` is `(currentValue / targetValue).clamp(0.0, 1.0)`, as at
//   the M25 start. W7 (lead correction): it has NO defect. Dart's `clamp`
//   compares with `compareTo`, which ranks NaN above every number, so 0 / 0
//   gives 1.0, a finite value; 3 / 0 gives 1.0 and -3 / 0 gives 0.0. Which
//   ring a target-0 habit should draw is an owner decision (Q3), so the W6
//   and W6b guards were removed and these tests pin the start's outputs.
// * `incrementValue` / `decrementValue` clamped to `0 .. targetValue * 3`: a
//   negative target made the upper bound below the lower one, and `clamp`
//   threw an ArgumentError. The upper bound is floored at 0 (M23-NF-07).
//
// NOT changed (OWNER, NUM-04): fractional targets (`toInt()` truncation,
// 7.5 -> 7, pinned here as today's premise only), whether 0 or under 1 is a
// valid target, and what the card's Slider draws for a target <= 0.
//
// MOCKED: a CoachProgramService and a ScoreService that answer from memory;
// the real auth client (support/two_member_postgrest.dart), A signed in.
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission25/impl/W6/before/ (logs/NUM-04_before.log), for the step
// tests. The progress pins are the start's own outputs: they fail on W6b's
// NaN-only guard (cplus-run/mission25/impl/W7/logs/item0_before.log).

Habit _habit(int target, int current) => Habit(
      id: 'h1',
      name: 'Water',
      emoji: '💧',
      category: HabitCategory.nutrition,
      targetValue: target,
      unit: 'glasses',
      currentStreak: 0,
      longestStreak: 0,
      completedDates: const [],
      isCompletedToday: false,
      currentValue: current,
    );

class _Habits extends CoachProgramService {
  _Habits(this.target);
  final Object? target;
  final logged = <double>[];
  @override
  Future<List<Map<String, dynamic>>> getMyHabits() async => [
        {
          'id': 'h1',
          'name': 'Water',
          'emoji': '💧',
          'category': 'nutrition',
          'target_value': target,
          'unit': 'glasses',
        }
      ];
  @override
  Future<List<Map<String, dynamic>>> getTodayHabitLogs() async => [];
  @override
  Future<Map<String, ({Set<String> days, int streak})>>
      getHabitHistory() async => const {};
  @override
  Future<void> logHabit(String habitId,
      {double value = 1, bool completed = true}) async {
    logged.add(value);
  }
}

class _Score extends ScoreService {
  @override
  Future<void> addHabitPoints(int completed, int total) async {}
}

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // Habit reminders remember their owner in shared preferences on load
    // (as m22_goal_habit_non_finite_numbers_test sets up).
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dexterous.com/flutter/local_notifications'),
            (call) async => call.method == 'initialize' ? true : null);
    await initTwoMemberSupabase(CoachToolsServer());
    await signInAs(memberA);
  });

  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  group('Habit.progress', () {
    // W7: lead correction. W6 and W6b pinned 0.0 here; 1.0 is what the M25
    // start computes (NaN.clamp(0, 1) is 1.0), and changing it is owner Q3.
    test(
        'a target of 0 with nothing done keeps the start\'s clamp: 1.0 (owner '
        'Q3)', () {
      expect(_habit(0, 0).progress, 1.0,
          reason: 'NUM-04 (W7): 0 / 0 is NaN, and NaN.clamp(0, 1) is 1.0');
    });

    // W6b: lead-approved correction (REVIEW_W6 F2). W6 pinned 0.0 here, an
    // empty ring for a habit with something logged: a display decision (Q3).
    test('a target of 0 with something logged keeps its clamp: 1.0', () {
      expect(_habit(0, 3).progress, 1.0,
          reason: 'REVIEW_W6 F2: 3 / 0 is Infinity, clamped to 1.0 at the '
              'M25 start');
    });

    test('a negative target is no progress', () {
      expect(_habit(-2, 0).progress, 0.0);
    });

    test('control: a positive target is as before', () {
      expect(_habit(8, 0).progress, 0.0);
      expect(_habit(8, 2).progress, 0.25);
      expect(_habit(8, 8).progress, 1.0);
      expect(_habit(8, 12).progress, 1.0);
    });
  });

  group('LiveHabitNotifier step up / down', () {
    Future<(ProviderContainer, _Habits)> load(Object? target) async {
      final svc = _Habits(target);
      final c = ProviderContainer(overrides: [
        currentUserProvider.overrideWithValue(null),
        liveHabitNotifierProvider
            .overrideWith((ref) => LiveHabitNotifier(svc, _Score())),
      ]);
      addTearDown(c.dispose);
      c.listen<Object?>(liveHabitNotifierProvider, (_, __) {});
      await _settle();
      return (c, svc);
    }

    for (final step in ['incrementValue', 'decrementValue']) {
      test(
          'THE defect: $step on a habit whose target is -2 does not throw; '
          'the value stays at the floor, 0', () async {
        final (c, svc) = await load(-2);
        final n = c.read(liveHabitNotifierProvider.notifier);
        expect(
            c.read(liveHabitNotifierProvider).valueOrNull!.single.targetValue,
            -2,
            reason: 'premise');
        expect(
            () => step == 'incrementValue'
                ? n.incrementValue('h1')
                : n.decrementValue('h1'),
            returnsNormally,
            reason: 'NUM-04: clamp(0, -6) threw an ArgumentError');
        await _settle();
        expect(svc.logged, [0]);
        expect(
            c.read(liveHabitNotifierProvider).valueOrNull!.single.currentValue,
            0);
      });
    }

    test('control: a positive target steps by one, up to three times it',
        () async {
      final (c, svc) = await load(1);
      final n = c.read(liveHabitNotifierProvider.notifier);
      for (var i = 0; i < 4; i++) {
        n.incrementValue('h1');
        await _settle();
      }
      n.decrementValue('h1');
      await _settle();
      expect(svc.logged, [1, 2, 3, 3, 2]);
    });

    test('premise, OWNER-pending (not changed): a 7.5 target is read as 7',
        () async {
      final (c, _) = await load(7.5);
      expect(
          c.read(liveHabitNotifierProvider).valueOrNull!.single.targetValue, 7);
    });
  });
}
