import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/resume_workout_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// M18 · workout sweep A2. Home's Resume banner drew a failed active-session
// lookup exactly as "no workout in progress": nothing. A member mid-workout
// lost the way back to it, and nothing was recorded. The Train hub already
// says so in the banner's place (P0-FL-40: SectionLoadFailure, "your workout
// in progress", Try again, recorded once); the banner now does the same.
//
// HOW TO SEE IT FAIL: restore
// lib/features/workout/presentation/resume_workout_banner.dart from
// cplus-run/mission18/before_copies/workout_a2/.

final _session = WorkoutSessionRecord(
  id: 's-1',
  userId: 'u-1',
  workoutId: 'w-1',
  workoutTitle: 'Lower Body',
  status: 'in_progress',
  startedAt: DateTime.now().subtract(const Duration(minutes: 12, seconds: 30)),
  elapsedSeconds: 720,
);

void main() {
  late List<AppFailure> reported;
  setUp(() {
    reported = [];
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> pump(
      WidgetTester t, Future<WorkoutSessionRecord?> Function() read,
      {String? uid = 'u-1'}) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        restoringUserIdProvider.overrideWithValue(uid),
        activeSessionProvider.overrideWith((ref) => read()),
      ],
      child: const MaterialApp(home: Scaffold(body: ResumeWorkoutBanner())),
    ));
    await t.pumpAndSettle();
  }

  testWidgets('a failed lookup is said, recorded once, and Try again reads it',
      (t) async {
    var reads = 0;
    await pump(t, () async {
      reads++;
      if (reads == 1) throw Exception('lookup refused SECRET');
      return _session;
    });
    expect(find.text("Couldn't load your workout in progress"), findsOneWidget,
        reason: 'THE defect: a failed lookup drew nothing, as "no workout"');
    expect(find.textContaining('SECRET'), findsNothing);
    expect(reported.map((f) => f.origin), ['ResumeWorkoutBanner.activeSession'],
        reason: 'recorded, once');
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(reads, 2);
    expect(find.text('Resume Workout?'), findsOneWidget,
        reason: 'the retry finds the workout in progress');
    expect(find.text("Couldn't load your workout in progress"), findsNothing);
    expect(reported, hasLength(1));
  });

  testWidgets('while Try again is reading, the failure stays, busy', (t) async {
    var reads = 0;
    final retry = Completer<WorkoutSessionRecord?>();
    await pump(t, () async {
      reads++;
      if (reads == 1) throw Exception('lookup refused');
      return retry.future;
    });
    await t.tap(find.text('Try again'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(reads, 2, reason: 'premise: the retry is reading');
    expect(find.text("Couldn't load your workout in progress"), findsOneWidget,
        reason: 'not blinked away while the retry reads');
    expect(find.text('Try again'), findsNothing, reason: 'busy');
    retry.complete(_session);
    await t.pumpAndSettle();
    expect(find.text('Resume Workout?'), findsOneWidget);
  });

  testWidgets('control: no workout in progress draws nothing', (t) async {
    await pump(t, () async => null);
    expect(find.text('Resume Workout?'), findsNothing);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(reported, isEmpty);
  });

  testWidgets('control: a workout in progress is offered', (t) async {
    await pump(t, () async => _session);
    expect(find.text('Resume Workout?'), findsOneWidget);
    expect(reported, isEmpty);
  });

  testWidgets('nobody signed in: a failed lookup is not said', (t) async {
    await pump(t, () async => throw Exception('no'), uid: null);
    expect(find.textContaining("Couldn't"), findsNothing);
    // Review S11-8: nor recorded (the listener reports only for a member).
    expect(reported, isEmpty);
  });
}
