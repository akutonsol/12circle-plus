// J7 · Resume when the program read fails (P5 app-journey audit, P2).
//
// Every "Resume" entry point (the Home banner, the Train hub, the Zone entry)
// goes through `bindSessionToSelectedWorkout`. It read the member's whole
// assigned program BEFORE looking at the session's own workout snapshot, so a
// program read that failed (offline, a slow PostgREST, a coach mid-edit) made
// Resume fail even for a session that carries everything needed to rebuild it.
// The cold-start restorer already tries the snapshot first; the tap path now
// does too.
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/data/workout_snapshot.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/in_memory_workout_session_store.dart';

const _uid = 'member-resume';

void main() {
  late InMemoryWorkoutSessionStore store;
  late int programReads;
  late WidgetRef at;
  late ProviderContainer c;

  final Workout sample = WorkoutService().getSampleWorkouts().first;

  Future<void> mount(WidgetTester t, {required bool programFails}) async {
    store = InMemoryWorkoutSessionStore();
    programReads = 0;
    c = ProviderContainer(overrides: [
      restoringUserIdProvider.overrideWithValue(_uid),
      workoutSessionStoreProvider.overrideWithValue(store),
      workoutsProvider.overrideWithValue(const []),
      assignedWorkoutsProvider.overrideWith((ref) async {
        programReads++;
        if (programFails) throw StateError('program read failed');
        return [sample];
      }),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Consumer(builder: (context, ref, _) {
          at = ref;
          return const SizedBox();
        }),
      ),
    ));
  }

  testWidgets('a session with its own snapshot resumes although the program cannot be read',
      (t) async {
    await mount(t, programFails: true);
    final record = await store.createSession(
      userId: _uid,
      workoutId: sample.id,
      workoutTitle: sample.title,
      workoutSnapshot: workoutToSnapshot(sample),
    );

    Workout? bound;
    Object? thrown;
    await t.runAsync(() async {
      try {
        bound = await bindSessionToSelectedWorkout(at, record);
      } catch (e) {
        thrown = e;
      }
    });

    expect(thrown, isNull, reason: 'THE defect: the failed program read failed Resume');
    expect(bound?.title, sample.title);
    expect(c.read(selectedWorkoutProvider)?.title, sample.title);
    expect(programReads, 0, reason: 'the snapshot is enough; the program is not read');
  });

  testWidgets('a session without a snapshot still needs the program, and its failure is not hidden',
      (t) async {
    await mount(t, programFails: true);
    final record = await store.createSession(
      userId: _uid,
      workoutId: sample.id,
      workoutTitle: sample.title,
      workoutSnapshot: const {},
    );

    Object? thrown;
    await t.runAsync(() async {
      try {
        await bindSessionToSelectedWorkout(at, record);
      } catch (e) {
        thrown = e;
      }
    });
    expect(thrown, isA<StateError>(),
        reason: 'no snapshot: the failure stays a failure (the callers show a retry), never "nothing to resume"');
    expect(c.read(selectedWorkoutProvider), isNull);
  });

  testWidgets('control: a session without a snapshot is matched against a readable program',
      (t) async {
    await mount(t, programFails: false);
    final record = await store.createSession(
      userId: _uid,
      workoutId: sample.id,
      workoutTitle: sample.title,
      workoutSnapshot: const {},
    );
    Workout? bound;
    await t.runAsync(() async => bound = await bindSessionToSelectedWorkout(at, record));
    expect(bound?.id, sample.id);
    expect(programReads, 1);
  });

  testWidgets("control: another member's record is never bound", (t) async {
    await mount(t, programFails: true);
    final record = await store.createSession(
      userId: 'someone-else',
      workoutId: sample.id,
      workoutTitle: sample.title,
      workoutSnapshot: workoutToSnapshot(sample),
    );
    Workout? bound;
    await t.runAsync(() async => bound = await bindSessionToSelectedWorkout(at, record));
    expect(bound, isNull);
    expect(c.read(selectedWorkoutProvider), isNull);
  });
}
