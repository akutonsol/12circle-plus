import 'dart:io';

import 'package:circle_fitness/features/coach/data/coach_program_service.dart'
    show habitStreakFrom;
import 'package:flutter_test/flutter_test.dart';

import '../support/dst_premise.dart';

// M18 · STREAK (same class as CN-6's photo streak, M18-DST and CL-2).
//
// A habit's streak is the run of consecutive calendar days it was completed,
// ending today, or yesterday when today is not done yet
// (`CoachProgramService.getHabitStreaks`, which feeds the habits board). It
// walked back from `DateTime.now()` in 24-hour steps, and `logged_date` is a
// calendar date. Across a clock change a 24-hour step is not a day:
//
//   * 2026-03-09 00:30 (New York, the night after the clocks go forward):
//     24 hours back is Mar 7 23:30, so Mar 8 was never looked at — a habit
//     done on the 7th, 8th and 9th showed a streak of 2;
//   * 2026-11-02 23:30 (the evening after the clocks go back): 24 hours back
//     is Nov 1 23:30 and the next step Nov 1 00:30, so Nov 1 counted twice —
//     a 3-day streak showed 4.
//
// HOW TO SEE IT FAIL: run with `TZ=America/New_York` (the gates do). In a zone
// with no clock change on these dates the two agree; the premise test says
// which zone ran. The source guard at the end holds in any zone.

void main() {
  test('just after midnight, the night the clocks go forward: no day skipped',
      () {
    dstPremise();
    expect(
        habitStreakFrom({'2026-03-07', '2026-03-08', '2026-03-09'},
            DateTime(2026, 3, 9, 0, 30)),
        3);
  });

  test('late evening, the day after the clocks go back: no day counted twice',
      () {
    dstPremise();
    expect(
        habitStreakFrom({'2026-10-31', '2026-11-01', '2026-11-02'},
            DateTime(2026, 11, 2, 23, 30)),
        3);
  });

  test('today not done yet: the streak ends yesterday', () {
    expect(
        habitStreakFrom({'2026-06-13', '2026-06-14'}, DateTime(2026, 6, 15, 9)),
        2);
  });

  test('a gap ends the streak; nothing done is 0', () {
    expect(
        habitStreakFrom(
            {'2026-06-15', '2026-06-14', '2026-06-12'}, DateTime(2026, 6, 15)),
        2);
    expect(habitStreakFrom(<String>{}, DateTime(2026, 6, 15)), 0);
    expect(habitStreakFrom({'2026-06-13'}, DateTime(2026, 6, 15)), 0,
        reason: 'neither today nor yesterday');
  });

  test('across a month and a year boundary', () {
    expect(
        habitStreakFrom({'2026-12-30', '2026-12-31', '2027-01-01'},
            DateTime(2027, 1, 1, 20)),
        3);
  });

  // Zone-independent (CI runs in UTC). Source scan, as
  // m18_photo_streak_step_guard_test.dart. Not mocked.
  test('the streak steps back by calendar day, never by a Duration', () {
    final src = File('lib/features/coach/data/coach_program_service.dart')
        .readAsStringSync();
    final start = src.indexOf('int habitStreakFrom(');
    expect(start, isNot(-1), reason: 'premise: habitStreakFrom is in the file');
    final end = src.indexOf('\n}\n', start);
    final body = src.substring(start, end);
    expect(body.contains('Duration('), isFalse,
        reason: 'step with DateTime(y, m, d - 1), not a Duration');
    // M18 · FT-11: and the coach's habit streaks are counted by it, not by a
    // walk of their own.
    expect(src, contains('habitStreakFrom(entry.value, now)'),
        reason: 'getHabitStreaks counts with habitStreakFrom');
  });
}
