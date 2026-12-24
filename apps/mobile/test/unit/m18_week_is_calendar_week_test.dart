import 'dart:io';

import 'package:circle_fitness/core/time/local_day.dart' show localWeekStart;
import 'package:circle_fitness/features/habits/domain/habit_row.dart'
    show completionsThisWeek;
import 'package:circle_fitness/features/home/presentation/home_screen.dart'
    show homeWeekWindow;
import 'package:circle_fitness/features/scoring/data/score_engine.dart'
    show workoutWeekKey;
import 'package:flutter_test/flutter_test.dart';

import '../support/dst_premise.dart';

// M18 · WEEK (Mission 19 backlog item "Home weeklyActivityProvider DST",
// brought forward; same class as CN-6, M18-DST and CL-2).
//
// "This week" is the member's own Monday 00:00 to the next Monday 00:00
// (home_screen.dart: "index 0 = Monday of current week"). It was found by
// stepping back from now in 24-hour units —
// `now.subtract(Duration(days: now.weekday - 1))` — at seven sites, and Home's
// end was `start.add(Duration(days: 7))`. Across a clock change those are not
// calendar days:
//
//   * 2026-11-01 (New York, DST ends) from 23:00: six 24-hour steps back from
//     Sunday 23:30 land on TUESDAY Oct 27 00:30. Home's bars, the coach
//     dashboard's week, the check-in strip and the weekly-workout award key
//     (`workout_week:` dedup) all started on Tuesday for that hour: Monday's
//     activity vanished and a second weekly award could be paid.
//   * the week of Oct 26 (25 hours longer by an hour): Home's end, start +
//     168 h, is Sunday 23:00, so meals and calls on Sunday 23:00–24:00 were in
//     no bar all week.
//   * the week of 2026-03-02 (an hour short): the end is Monday Mar 9 01:00,
//     so a call booked for next Monday 00:30 was counted in this Monday's bar.
//   * "the last 7 days" (`now.subtract(Duration(days: 6))`, as a date) on Nov 1
//     23:30 began Oct 27, so the 7-day strip held six days.
//
// HOW TO SEE IT FAIL: run with `TZ=America/New_York` (the gates do). In a zone
// with no clock change on these dates the 24-hour step and the calendar agree;
// each dated case skips there and says so (`dstPremise`), and FAILS if
// New York was asked for and not honoured. The source guard at the end holds in
// any zone (CI runs in UTC).

void main() {
  group('the week starts on its Monday at 00:00', () {
    test('late on the Sunday the clocks go back: still Monday Oct 26', () {
      dstPremise();
      expect(localWeekStart(DateTime(2026, 11, 1, 23, 30)),
          DateTime(2026, 10, 26));
    });

    test('every day of an ordinary week gives the same Monday', () {
      for (var d = 0; d < 7; d++) {
        for (final h in [0, 12, 23]) {
          expect(localWeekStart(DateTime(2026, 6, 15 + d, h, 30)),
              DateTime(2026, 6, 15),
              reason: 'June ${15 + d} $h:30');
        }
      }
    });

    test('across a month and a year boundary', () {
      expect(localWeekStart(DateTime(2027, 1, 2, 9)), DateTime(2026, 12, 28));
      expect(localWeekStart(DateTime(2026, 3, 1, 9)), DateTime(2026, 2, 23));
    });
  });

  group("Home's week runs Monday 00:00 to the next Monday 00:00", () {
    test('the long week (DST ends) reaches Sunday midnight, not 23:00', () {
      dstPremise();
      final (start, end) = homeWeekWindow(DateTime(2026, 10, 28, 12));
      expect(start, DateTime(2026, 10, 26));
      expect(end, DateTime(2026, 11, 2),
          reason: 'a meal at 23:30 on Sunday Nov 1 is in this week (the end '
              'was 23:00, so it was in no bar)');
    });

    test('the short week (DST starts) ends at next Monday 00:00, not 01:00',
        () {
      dstPremise();
      final (start, end) = homeWeekWindow(DateTime(2026, 3, 4, 12));
      expect(start, DateTime(2026, 3, 2));
      expect(end, DateTime(2026, 3, 9),
          reason: 'a call next Monday at 00:30 is not this week');
    });

    test('late on the Sunday the clocks go back: the week still has Monday',
        () {
      dstPremise();
      final (start, end) = homeWeekWindow(DateTime(2026, 11, 1, 23, 30));
      expect(start, DateTime(2026, 10, 26));
      expect(end, DateTime(2026, 11, 2));
    });
  });

  group('the weekly-workout award key names one week', () {
    test('Sunday 23:30 after the clocks go back is the week of Oct 26', () {
      dstPremise();
      expect(workoutWeekKey(DateTime(2026, 11, 1, 23, 30)), '2026-10-26',
          reason: 'a key of 2026-10-27 is a new week: a second award');
      expect(workoutWeekKey(DateTime(2026, 10, 26, 8)), '2026-10-26');
    });

    test(
        'the key keeps its stored form (no zero padding): the same week '
        'dedups against keys already written', () {
      expect(workoutWeekKey(DateTime(2026, 6, 17, 8)), '2026-6-15');
      expect(workoutWeekKey(DateTime(2027, 1, 2, 9)), '2026-12-28');
    });
  });

  // review_final FL-4: the habit row's "N of 7 this week" (habit_row.dart).
  group('the habit row\'s last seven days are seven calendar days', () {
    test('in the week the clocks go back, Nov 1 is still counted on Nov 7', () {
      dstPremise();
      final days = [for (var d = 1; d <= 7; d++) DateTime(2026, 11, d, 9)];
      expect(completionsThisWeek(days, now: DateTime(2026, 11, 7, 12)), 7);
    });

    test('control: an ordinary week counts its seven days, not the eighth', () {
      final days = [for (var d = 14; d <= 21; d++) DateTime(2026, 6, d, 9)];
      expect(completionsThisWeek(days, now: DateTime(2026, 6, 21, 12)), 7);
    });
  });

  // Zone-independent: a Dart process cannot change its own zone, so in UTC
  // (CI) the dated cases above pass on either arithmetic. This holds the
  // sites to the calendar form. Source scan, as
  // m18_photo_streak_step_guard_test.dart. Not mocked.
  test('no week or 7-day bound is stepped in 24-hour units', () {
    final sites = <String, List<String>>{
      'lib/features/home/presentation/home_screen.dart': [
        'subtract(Duration(days: now.weekday - 1))',
        'add(const Duration(days: 7))',
      ],
      'lib/features/scoring/data/score_engine.dart': [
        'subtract(Duration(days: n.weekday - 1))',
      ],
      'lib/features/dashboard/presentation/coach_dashboard_screen.dart': [
        'subtract(Duration(days: now.weekday - 1))',
      ],
      'lib/features/insights/domain/insights_provider.dart': [
        'subtract(Duration(days: now.weekday - 1))',
        'subtract(const Duration(days: 6))',
      ],
      'lib/features/compliance/data/compliance_service.dart': [
        'subtract(Duration(days: now.weekday - 1))',
        'subtract(const Duration(days: 6))',
      ],
      'lib/features/coach/data/score_service.dart': [
        'subtract(Duration(days: 6))',
      ],
      'lib/features/checkins/presentation/checkin_screen.dart': [
        'subtract(Duration(days: now.weekday - 1))',
        'add(Duration(days: i))',
      ],
      'lib/features/checkins/presentation/daily_checkin_screen.dart': [
        'subtract(Duration(days: now.weekday - 1))',
        'add(const Duration(days: 6))',
      ],
      // review_final FL-4 / FT-2: the habit row, and the shared helpers every
      // site above now uses (a regression there passes in UTC and Jamaica).
      'lib/features/habits/domain/habit_row.dart': [
        'subtract(const Duration(days: 6))',
      ],
    };
    final helpers = File('lib/core/time/local_day.dart')
        .readAsLinesSync()
        .map((l) => l.split('//').first)
        .join('\n');
    final weekStart = RegExp(r'DateTime localWeekStart\([^)]*\)\s*=>[^;]*;')
        .firstMatch(helpers)
        ?.group(0);
    expect(weekStart, isNotNull, reason: 'localWeekStart not found');
    expect(weekStart!.contains('Duration('), isFalse,
        reason: 'localWeekStart must step by the calendar: $weekStart');
    final found = <String>[];
    // M18 · FT-11: beyond the exact old strings, any 24-hour step by a
    // weekday, 6 or 7 days in these files (comments aside), with or without
    // `const` and however it is spaced.
    final anyWeekStep =
        RegExp(r'Duration\(\s*days:\s*([^)]*weekday[^)]*|7|6)\s*\)');
    sites.forEach((path, banned) {
      final src = File(path).readAsStringSync();
      for (final b in banned) {
        if (src.contains(b)) found.add('$path: $b');
      }
      final code = src.split('\n').map((l) => l.split('//').first).join('\n');
      for (final m in anyWeekStep.allMatches(code)) {
        found.add('$path: ${m.group(0)}');
      }
    });
    expect(found, isEmpty,
        reason: 'step by calendar day: localWeekStart(now), '
            'DateTime(y, m, d + n)');
  });
}
