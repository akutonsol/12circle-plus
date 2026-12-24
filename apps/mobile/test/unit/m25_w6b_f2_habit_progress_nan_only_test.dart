import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · W6b · F2 (REVIEW_W6 F2), re-pinned in W7 (lead correction).
//
// `Habit.progress` is `(currentValue / targetValue).clamp(0.0, 1.0)`, the M25
// start's expression, restored byte-for-byte in W7. It has NO defect: Dart's
// `clamp` compares with `compareTo`, which ranks NaN above every number, so
// 0 / 0 (NaN) gives 1.0, a finite value, as 3 / 0 (Infinity) does. W6's
// `targetValue > 0` guard and W6b's NaN-only guard both changed what a
// target-0 habit draws, which is an owner decision (Q3). Every pin here is the
// start's own output.
//
// [_start] is the start manifest's expression, verbatim
// (habit_model.dart b49ca76a…, cplus-run/mission25/impl/W6/before/).
//
// M26 · W5 · M25-TIA-16 (b): the -3..3 x -3..9 grid below compares the lib
// with [_start], a verbatim copy of the lib's own expression: a DRIFT pin
// (the expression may not change), not independent expected values.
//
// MOCKED: nothing; `Habit` is a plain model.
// HOW TO SEE IT FAIL: habit_model.dart from
// cplus-run/mission25/impl/W7/before/ (W6b's NaN-only guard): the two 0 / 0
// tests fail (W7 logs/item0_before.log).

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

/// What the M25 start computed for [target] and [current].
double _start(int target, int current) => (current / target).clamp(0.0, 1.0);

void main() {
  group('0 / 0 (no defect; owner Q3)', () {
    test("a target of 0 with nothing logged keeps the start's clamp: 1.0", () {
      expect(_start(0, 0), 1.0, reason: 'premise: NaN.clamp(0, 1) is 1.0');
      expect(_habit(0, 0).progress, 1.0,
          reason: 'W7 lead correction: the start draws a full ring; '
              'changing it is owner Q3');
    });

    test('control: no other (target, current) pair gives NaN', () {
      for (var t = -3; t <= 3; t++) {
        for (var c = -3; c <= 9; c++) {
          if (t == 0 && c == 0) continue;
          expect((c / t).isNaN, isFalse, reason: '$c / $t');
        }
      }
    });
  });

  group("every other ratio keeps the start's clamp", () {
    test('target 0, 3 logged: 3 / 0 = Infinity clamps to 1.0 (a full ring)',
        () {
      expect(_start(0, 3), 1.0, reason: 'premise');
      expect(_habit(0, 3).progress, 1.0,
          reason: 'REVIEW_W6 F2: W6 made this an empty ring');
    });

    test('target 0, -3 logged: -Infinity clamps to 0.0', () {
      expect(_start(0, -3), 0.0, reason: 'premise');
      expect(_habit(0, -3).progress, 0.0);
    });

    test('a negative target, nothing logged: -0.0 clamps to 0.0', () {
      expect(_habit(-2, 0).progress, 0.0);
    });

    test('a negative target, 3 logged: -1.5 clamps to 0.0', () {
      expect(_habit(-2, 3).progress, 0.0);
    });

    test('a negative target, -3 logged: 1.5 clamps to 1.0', () {
      expect(_start(-2, -3), 1.0, reason: 'premise');
      expect(_habit(-2, -3).progress, 1.0,
          reason: 'REVIEW_W6 F2: W6 made this 0.0');
    });

    test('control: a positive target is as before', () {
      expect(_habit(8, 0).progress, 0.0);
      expect(_habit(8, 2).progress, 0.25);
      expect(_habit(8, 8).progress, 1.0);
      expect(_habit(8, 12).progress, 1.0);
    });

    test(
        'every target -3..3 and logged value -3..9 other than 0 / 0 gives '
        "exactly the start's value, and a finite one", () {
      final differ = <String>[];
      for (var t = -3; t <= 3; t++) {
        for (var c = -3; c <= 9; c++) {
          if (t == 0 && c == 0) continue;
          final p = _habit(t, c).progress;
          if (p != _start(t, c) || !p.isFinite) {
            differ.add('$c/$t: $p, start ${_start(t, c)}');
          }
        }
      }
      expect(differ, isEmpty);
    });
  });
}
