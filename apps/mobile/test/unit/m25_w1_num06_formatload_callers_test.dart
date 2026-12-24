import 'dart:convert';

import 'package:circle_fitness/features/workout/data/models/exercise_model.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/data/workout_snapshot.dart';
import 'package:circle_fitness/features/workout/domain/exercise_brief.dart';
import 'package:circle_fitness/features/workout/domain/plan_summary.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · W1 · NUM-06 remainder (REVIEW_I4_NUMERIC §1; M24 I4_X4 fixed
// only the history caller) · formatLoad's other callers.
//
// `formatLoad` (load_format.dart:31-32) rounds `(v * 10).round()`, which throws
// an UnsupportedError for NaN and ±Infinity. A prescribed load reaches it from
// a program's jsonb: `WorkoutContract.optionalNum` accepts any `num` >= 0, and
// a `1e400` in jsonb is decoded by Dart's JSON parser as `double.infinity`
// (F2 in the review). So:
//   * workoutSummaryLine (plan_summary.dart:49) — the Train hub's hero line
//     and Home's session card — threw for the whole card;
//   * prescriptionLine (exercise_brief.dart:103) — the workout detail's row
//     line, its accessible name and the info sheet — threw for the row.
// A load that is not a finite number is now what a missing one is at each
// site: the "heaviest set" clause is dropped / the load is omitted (the
// existing rules for null). formatLoad itself is unchanged.
//
// NaN cannot come from jsonb (no JSON number is NaN, and the contract refuses
// the string), and NaN > 0 is false, so it never reached formatLoad: pinned
// as a control. HOW TO SEE IT FAIL: plan_summary.dart and exercise_brief.dart
// from mission25/impl/W1/before/.

Exercise _ex(String name) => Exercise(
    id: name,
    name: name,
    category: 'Strength',
    muscleGroup: 'Legs',
    equipment: 'Barbell',
    difficulty: 'Intermediate',
    description: '',
    instructions: const []);

WorkoutExercise _we(String name, List<double?> loads) => WorkoutExercise(
      exercise: _ex(name),
      sets: [
        for (var i = 0; i < loads.length; i++)
          WorkoutSet(
              setNumber: i + 1, reps: 6, weightKg: loads[i], restSeconds: 120),
      ],
    );

Workout _w(List<WorkoutExercise> exercises) => Workout(
    id: 'w1',
    title: 'Session',
    description: '',
    estimatedDuration: 48,
    difficulty: 'Intermediate',
    category: 'Strength',
    exercises: exercises);

/// A program day as stored, with [load] written into the jsonb text as is
/// (`1e400` is a valid JSON number, which Dart decodes as Infinity).
Workout _fromJsonb(String load) => programWorkoutToWorkout(
    jsonDecode('{"id": "d1", "title": "Day 1", "exercises": ['
        '{"name": "Back squat", "sets": 4, "reps": 6, "weight_kg": $load, '
        '"rest_seconds": 120},'
        '{"name": "Bench press", "sets": 3, "reps": 8, "weight_kg": 62.5, '
        '"rest_seconds": 90}]}') as Map<String, dynamic>);

void main() {
  group('premise: the stored prescription reaches the model as Infinity', () {
    test('1e400 in jsonb decodes to Infinity and passes the contract', () {
      final w = _fromJsonb('1e400');
      expect(w.exercises.first.sets.first.weightKg, double.infinity,
          reason: 'F2: the contract (min: 0) lets it through');
    });
  });

  group('plan_summary · workoutSummaryLine', () {
    test('THE defect: an Infinity load read from jsonb', () {
      final w = _fromJsonb('1e400');
      late String line;
      expect(() => line = workoutSummaryLine(w), returnsNormally,
          reason: 'THE defect: formatLoad threw an UnsupportedError and the '
              'hero card failed');
      expect(line, startsWith('2 exercises'));
      expect(line, endsWith(' · heaviest set 62.5 kg'),
          reason: 'the unreadable load is skipped, as a null one; the '
              'heaviest readable set is the clause');
      expect(line, isNot(contains('Infinity')));
    });

    test('an Infinity load is the only load: the clause is dropped', () {
      final w = _w([
        _we('Back squat', [double.infinity, double.infinity])
      ]);
      late String line;
      expect(() => line = workoutSummaryLine(w, metric: false), returnsNormally,
          reason: 'THE defect: UnsupportedError');
      expect(line, '1 exercise · 48 min',
          reason: 'as with no prescribed load: no "heaviest set"');
      expect(line, isNot(contains('Infinity')));
      expect(heaviestPrescribedLoad(w), isNull,
          reason: 'null and an unreadable load are the same answer');
    });

    test('control: NaN never reached formatLoad (NaN > 0 is false)', () {
      final w = _w([
        _we('Back squat', [double.nan, 60])
      ]);
      expect(workoutSummaryLine(w), '1 exercise · 48 min · heaviest set 60 kg');
    });

    test('control: finite loads read exactly as before', () {
      final w = _w([
        _we('Back squat', [60, 62.5]),
        _we('Row', [null])
      ]);
      expect(
          workoutSummaryLine(w), '2 exercises · 48 min · heaviest set 62.5 kg');
      expect(workoutSummaryLine(w, metric: false),
          '2 exercises · 48 min · heaviest set 137.8 lb');
      expect(heaviestPrescribedLoad(w), 62.5);
    });
  });

  group('exercise_brief · prescriptionLine', () {
    test('THE defect: an Infinity load read from jsonb', () {
      final squat = _fromJsonb('1e400').exercises.first;
      late String line;
      expect(() => line = prescriptionLine(squat), returnsNormally,
          reason: 'THE defect: formatLoad threw and the row failed');
      expect(line, '4 × 6 · rest 120 s',
          reason: 'omitted, as a missing weight is');
      expect(() => rowLabel(1, squat, metric: false), returnsNormally,
          reason: "the row's accessible name is built from the same line");
      expect(
          rowLabel(1, squat, metric: false), '1 Back squat 4 × 6 · rest 120 s');
      expect(() => exerciseBrief(squat, library: (_) => null), returnsNormally,
          reason: 'the info sheet is built from the same line');
    });

    test('control: NaN is omitted, as before', () {
      expect(prescriptionLine(_we('Back squat', [double.nan])),
          '1 × 6 · rest 120 s');
    });

    test('control: a finite load reads exactly as before', () {
      final bench = _fromJsonb('100').exercises[1];
      expect(prescriptionLine(bench), '3 × 8 · 62.5 kg · rest 90 s');
      expect(prescriptionLine(bench, metric: false),
          '3 × 8 · 137.8 lb · rest 90 s');
      expect(prescriptionLine(_fromJsonb('100').exercises.first),
          '4 × 6 · 100 kg · rest 120 s');
    });
  });
}
