import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_session_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/in_memory_workout_session_store.dart';

// Mission 17 · review of WK-4 (workout review F6) · DONE RATE after a start
// that supersedes another session.
//
// DONE RATE counts abandoned sessions (WK-4: End and Discard now re-read it).
// Starting a DIFFERENT workout while one is in progress abandons the open one
// (WorkoutSessionManager.startWorkout: "starting a different workout abandons
// the previous session"), and so does the manager's defensive clean-up of
// duplicate open rows — but neither re-read the rate, which the app keeps:
// the hub showed the old rate until a restart. The manager now says when it
// has abandoned a session, and the app's manager re-reads the rate then.
// Resuming the same workout abandons nothing and re-reads nothing.
//
// MOCKED: the in-memory session store (test/support), an overridden rate.
// HOW TO SEE IT FAIL: workout_session_manager.dart and workout_provider.dart
// from cplus-run/mission17/before_copies/revwk/
// (failfirst/m17_revwk_prefix.log; the manager group cannot compile on the old
// code — `onAbandoned` did not exist).

const _uid = '00000000-0000-4000-8000-0000000017a6';
final _a = WorkoutService().getSampleWorkouts().first;
final _b = WorkoutService().getSampleWorkouts()[1];

void main() {
  group('the manager says when it abandoned a session', () {
    test('a different workout, over an open one: told once', () async {
      var told = 0;
      final m = WorkoutSessionManager(InMemoryWorkoutSessionStore(),
          onAbandoned: (_) => told++);
      await m.startWorkout(userId: _uid, workout: _a);
      expect(told, 0, reason: 'nothing was open');
      await m.startWorkout(userId: _uid, workout: _b);
      expect(told, 1, reason: "A's session was abandoned");
    });

    test('control: the same workout again resumes, and is not told', () async {
      var told = 0;
      final m = WorkoutSessionManager(InMemoryWorkoutSessionStore(),
          onAbandoned: (_) => told++);
      final first = await m.startWorkout(userId: _uid, workout: _a);
      final again = await m.startWorkout(userId: _uid, workout: _a);
      expect(again.id, first.id, reason: 'premise: resumed');
      expect(told, 0);
    });

    test('the clean-up of duplicate open sessions: told', () async {
      var told = 0;
      final store = InMemoryWorkoutSessionStore();
      // Two open rows, as a pre-migration database may hold.
      final plain = WorkoutSessionManager(store);
      await plain.startWorkout(userId: _uid, workout: _a);
      store.rows.add({...store.rows.single, 'id': 'session-dup'});
      final m = WorkoutSessionManager(store, onAbandoned: (_) => told++);
      await m.activeSession(_uid);
      expect(told, 1);
    });
  });

  group("the app's manager re-reads DONE RATE", () {
    Future<(ProviderContainer, int Function())> app() async {
      var reads = 0;
      final c = ProviderContainer(overrides: [
        workoutSessionStoreProvider
            .overrideWithValue(InMemoryWorkoutSessionStore()),
        completionRateProvider.overrideWith((ref) async {
          reads++;
          return 0.5;
        }),
      ]);
      addTearDown(c.dispose);
      // The Train hub, holding the rate.
      final hub = c.listen(completionRateProvider, (_, __) {});
      addTearDown(hub.close);
      await c.read(completionRateProvider.future);
      return (c, () => reads);
    }

    test('after a start that abandoned another session', () async {
      final (c, reads) = await app();
      final m = c.read(workoutSessionManagerProvider);
      await m.startWorkout(userId: _uid, workout: _a);
      await c.read(completionRateProvider.future);
      expect(reads(), 1, reason: 'premise: nothing abandoned, no re-read');
      await m.startWorkout(userId: _uid, workout: _b);
      await c.read(completionRateProvider.future);
      expect(reads(), 2,
          reason: 'THE defect: the rate kept counting the superseded session '
              'as not abandoned');
    });
  });
}
