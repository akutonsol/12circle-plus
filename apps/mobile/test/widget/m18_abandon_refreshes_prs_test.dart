import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/resume_workout_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/in_memory_workout_session_store.dart';

// Mission 18 · review_post PL-2 (of CL-4).
//
// An abandoned session's kept set logs count toward PRs, the logged exercise
// names and strength progression (CL-4), and it counts against DONE RATE
// (M17 · WK-4). CL-4 made End re-read all four; the Resume banner's Discard
// and the session manager's abandons (a start that supersedes another
// session, the clean-up of duplicates) still re-read the rate alone, so the
// Progress screen's PRs kept counting a discarded session's sets as they
// were. Every abandon now goes through `refreshAfterAbandoned`.
//
// MOCKED: the in-memory session store, the four reads overridden to count.
// HOW TO SEE IT FAIL: workout_provider.dart and resume_workout_banner.dart from
// cplus-run/mission18/before_copies/post/
// (failfirst/m18_post_pl2_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000018b2';
final _a = WorkoutService().getSampleWorkouts().first;
final _b = WorkoutService().getSampleWorkouts()[1];

class _Reads {
  int rate = 0, prs = 0, names = 0, progression = 0;
  List<int> get all => [rate, prs, names, progression];
}

/// The app's container with the four reads counted, each held by a listener
/// (the Train hub and the Progress screen, open).
Future<(ProviderContainer, _Reads)> _app(
    {List<Override> more = const []}) async {
  final r = _Reads();
  final c = ProviderContainer(overrides: [
    completionRateProvider.overrideWith((ref) async {
      r.rate++;
      return 0.5;
    }),
    personalRecordsProvider.overrideWith((ref) async {
      r.prs++;
      return const [];
    }),
    loggedExerciseNamesProvider.overrideWith((ref) async {
      r.names++;
      return const [];
    }),
    exerciseProgressionProvider.overrideWith((ref, name) async {
      r.progression++;
      return const [];
    }),
    ...more,
  ]);
  addTearDown(c.dispose);
  for (final p in <ProviderListenable<Object?>>[
    completionRateProvider,
    personalRecordsProvider,
    loggedExerciseNamesProvider,
    exerciseProgressionProvider('Squat'),
  ]) {
    final sub = c.listen(p, (_, __) {});
    addTearDown(sub.close);
  }
  await _settle(c);
  return (c, r);
}

Future<void> _settle(ProviderContainer c) async {
  await c.read(completionRateProvider.future);
  await c.read(personalRecordsProvider.future);
  await c.read(loggedExerciseNamesProvider.future);
  await c.read(exerciseProgressionProvider('Squat').future);
}

void main() {
  test('a start that abandons another session re-reads all four', () async {
    final (c, r) = await _app(more: [
      workoutSessionStoreProvider
          .overrideWithValue(InMemoryWorkoutSessionStore()),
    ]);
    final m = c.read(workoutSessionManagerProvider);
    await m.startWorkout(userId: _uid, workout: _a);
    await _settle(c);
    expect(r.all, [1, 1, 1, 1], reason: 'premise: nothing abandoned yet');
    await m.startWorkout(userId: _uid, workout: _b);
    await _settle(c);
    expect(r.all, [2, 2, 2, 2],
        reason: "THE defect: A's kept sets were not re-read into PRs, names "
            'and progression (only the rate was)');
  });

  group('resume banner Discard', () {
    Future<_Reads> discard(WidgetTester t, {required bool fails}) async {
      final store = InMemoryWorkoutSessionStore();
      final id = store.seedSession(
          userId: _uid, workoutId: _a.id, workoutTitle: _a.title);
      final session = (await store.inProgressSessions(_uid)).single;
      expect(session.id, id, reason: 'premise');
      final (c, r) = await _app(more: [
        restoringUserIdProvider.overrideWithValue(_uid),
        activeSessionProvider.overrideWith((ref) async => session),
        workoutSessionStoreProvider
            .overrideWithValue(fails ? _FailingStore() : store),
      ]);
      await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: ResumeWorkoutBanner())),
      ));
      await t.pumpAndSettle();
      expect(find.text('Resume Workout?'), findsOneWidget, reason: 'premise');
      expect(r.all, [1, 1, 1, 1], reason: 'premise');
      await t.tap(find.byIcon(Icons.close_rounded));
      await t.pumpAndSettle();
      await t.runAsync(() => _settle(c));
      return r;
    }

    testWidgets('a discarded workout re-reads all four', (t) async {
      final r = await discard(t, fails: false);
      expect(find.text('Resume Workout?'), findsNothing, reason: 'premise');
      expect(r.all, [2, 2, 2, 2],
          reason: "THE defect: the discarded session's sets stayed in PRs");
    });

    testWidgets('control: a failed discard re-reads nothing', (t) async {
      final r = await discard(t, fails: true);
      expect(find.text('Resume Workout?'), findsOneWidget, reason: 'premise');
      expect(r.all, [1, 1, 1, 1]);
    });
  });
}

class _FailingStore extends Fake implements WorkoutSessionStore {
  @override
  Future<void> abandonSessions(Iterable<String> ids) async =>
      throw Exception('offline');
}
