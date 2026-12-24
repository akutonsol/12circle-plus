import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_session_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/in_memory_workout_session_store.dart';

// Mission 25 · TIDY3 · REVIEW_FIX5 N3 / FIX5 residual R2: the session
// manager says WHOSE sessions it abandoned.
//
// `onAbandoned` told the app only that something was abandoned, so the app
// could re-read only through the container that built the manager, which an
// account switch disposes (see
// test/widget/m25_tidy3_r2_abandon_refresh_follows_account_test.dart). Both
// abandons already had the member in hand (`startWorkout(userId:)`,
// `activeSession(userId)`); it is now passed on.
//
// MOCKED: the in-memory session store (support/).
// HOW TO SEE IT FAIL: workout_session_manager.dart from
// cplus-run/mission25/impl/TIDY3/before/ (logs/R2_before.log: this file
// cannot compile there, `onAbandoned` took no member; that is its fail-first).

const _a = '00000000-0000-4000-8000-0000000071a3';
const _b = '00000000-0000-4000-8000-0000000071b3';
final _w1 = WorkoutService().getSampleWorkouts().first;
final _w2 = WorkoutService().getSampleWorkouts()[1];

void main() {
  test('a start that supersedes an open session names its member', () async {
    final told = <String>[];
    final store = InMemoryWorkoutSessionStore();
    final m = WorkoutSessionManager(store, onAbandoned: told.add);
    await m.startWorkout(userId: _a, workout: _w1);
    await m.startWorkout(userId: _b, workout: _w1);
    expect(told, isEmpty, reason: 'premise: nothing of either was superseded');
    await m.startWorkout(userId: _a, workout: _w2);
    expect(told, [_a], reason: "A's open session was abandoned");
  });

  test('the clean-up of duplicate open sessions names its member', () async {
    final told = <String>[];
    final store = InMemoryWorkoutSessionStore();
    await WorkoutSessionManager(store).startWorkout(userId: _b, workout: _w1);
    store.rows.add({...store.rows.single, 'id': 'session-dup'});
    final m = WorkoutSessionManager(store, onAbandoned: told.add);
    await m.activeSession(_b);
    expect(told, [_b]);
  });

  test('control: nothing abandoned, nobody named', () async {
    final told = <String>[];
    final m = WorkoutSessionManager(InMemoryWorkoutSessionStore(),
        onAbandoned: told.add);
    final first = await m.startWorkout(userId: _a, workout: _w1);
    final again = await m.startWorkout(userId: _a, workout: _w1);
    expect(again.id, first.id, reason: 'premise: resumed');
    expect(await m.activeSession(_a), isNotNull);
    expect(told, isEmpty);
  });
}
