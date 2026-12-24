import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter_test/flutter_test.dart';

// M18 · review S12-1. The completion a failed set save lets go is the set's
// CURRENT unstored completion, tracked by the notifier
// (`saveStarted`/`saveEnded`). A save from an earlier workout — still out
// when the member finished, reset and ticked the same set (set ids repeat in
// every session of a workout) — must not un-tick the new one (review S11-1,
// scenario 2).

final _set = WorkoutService().getSampleWorkouts().first.exercises.first.sets[1];

void main() {
  test('a save from before a reset does not let the new completion go', () {
    final n = ActiveWorkoutNotifier();
    n.beginSession('s1');
    n.completeSet(_set);
    final oldSave = n.saveStarted(_set.id, completing: true);

    n.reset();
    n.beginSession('s2');
    n.completeSet(_set);
    final newSave = n.saveStarted(_set.id, completing: true);
    n.saveEnded(_set.id, newSave, stored: true, failed: false);

    n.saveEnded(_set.id, oldSave, stored: false, failed: true);
    expect(n.isSetCompleted(_set.id), isTrue,
        reason: "the old workout's failed save un-ticked the new set");
  });

  test('a save from before a reset, with the new save still out', () {
    final n = ActiveWorkoutNotifier();
    n.beginSession('s1');
    n.completeSet(_set);
    final oldSave = n.saveStarted(_set.id, completing: false);
    expect(oldSave, isNull, reason: 'premise: no completion was waiting');
    final oldTick = n.saveStarted(_set.id, completing: true);

    n.reset();
    n.beginSession('s2');
    n.completeSet(_set);
    n.saveEnded(_set.id, oldTick, stored: false, failed: true);
    expect(n.isSetCompleted(_set.id), isTrue,
        reason: 'reset cleared the marks: the old ticket is not current');
  });

  test('control: the only save of a completion fails, it is let go', () {
    final n = ActiveWorkoutNotifier();
    n.beginSession('s1');
    n.completeSet(_set);
    final save = n.saveStarted(_set.id, completing: true);
    n.saveEnded(_set.id, save, stored: false, failed: true);
    expect(n.isSetCompleted(_set.id), isFalse);
  });

  test('control: a save dropped unanswered (another member) decides nothing',
      () {
    final n = ActiveWorkoutNotifier();
    n.beginSession('s1');
    n.completeSet(_set);
    final save = n.saveStarted(_set.id, completing: true);
    n.saveEnded(_set.id, save, stored: false, failed: false);
    expect(n.isSetCompleted(_set.id), isTrue);
  });
}
