import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_day.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/resume_workout_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · WK-7 · the Home "Resume Workout?" banner's time.
//
// It said "Lower Body • 62 min elapsed" for a session started 62 minutes ago
// in which the member had trained 12 — Resume then opened the Zone with its
// clock at 12:00 — and "1440 min elapsed" for yesterday's. The Train hub
// names the same session "Started 1h 2m ago". The banner now uses those
// words, from one shared formatter (sessionStartedAgo, moved unchanged from
// the Train hub: the unit group pins its output, so the hub reads as before).
//
// MOCKED: overridden providers.
// HOW TO SEE IT FAIL: resume_workout_banner.dart from
// cplus-run/mission17/before_copies/wk7/ (failfirst/m17_wk7_prefix.log; the
// unit group cannot compile on the old code — the function did not exist).

WorkoutSessionRecord _session(Duration ago, {int trained = 720}) =>
    WorkoutSessionRecord(
      id: 's-1', userId: 'u-1', workoutId: 'w-1', workoutTitle: 'Lower Body',
      status: 'in_progress',
      // Half a minute in, so a minute boundary during the test changes nothing.
      startedAt: DateTime.now().subtract(ago + const Duration(seconds: 30)),
      elapsedSeconds: trained,
    );

Future<void> _pump(WidgetTester t, WorkoutSessionRecord s) async {
  await t.pumpWidget(ProviderScope(
    overrides: [
      restoringUserIdProvider.overrideWithValue('u-1'),
      activeSessionProvider.overrideWith((ref) async => s),
    ],
    child: const MaterialApp(home: Scaffold(body: ResumeWorkoutBanner())),
  ));
  await t.pumpAndSettle();
  expect(find.text('Resume Workout?'), findsOneWidget, reason: 'premise');
}

void main() {
  group('sessionStartedAgo (the Train hub\'s words, unchanged)', () {
    final now = DateTime(2026, 12, 6, 12);
    for (final (ago, words) in [
      (Duration.zero, 'Just started'),
      (const Duration(seconds: 59), 'Just started'),
      (const Duration(minutes: 12), 'Started 12m ago'),
      (const Duration(minutes: 62), 'Started 1h 2m ago'),
      (const Duration(hours: 26), 'Started 26h 0m ago'),
    ]) {
      test('$ago → "$words"', () {
        expect(sessionStartedAgo(now.subtract(ago), now: now), words);
      });
    }
  });

  testWidgets(
      '62 minutes after the start, the banner says when it started, '
      'not "62 min elapsed"', (t) async {
    await _pump(t, _session(const Duration(minutes: 62)));
    expect(find.textContaining('min elapsed'), findsNothing,
        reason:
            'THE defect: read as 62 minutes trained; the Zone resumes at 12');
    expect(find.text('Lower Body • Started 1h 2m ago'), findsOneWidget);
  });

  testWidgets("yesterday's session is not \"1440 min elapsed\"", (t) async {
    await _pump(t, _session(const Duration(hours: 24)));
    expect(find.textContaining('1440 min'), findsNothing, reason: 'THE defect');
    expect(find.text('Lower Body • Started 24h 0m ago'), findsOneWidget);
  });
}
