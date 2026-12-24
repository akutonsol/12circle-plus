import 'dart:io';

import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_phase.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/dst_premise.dart';

// Mission 18 · AW-1 (Workstream F · F-15) · the cycle day, phase, next period
// and fertile window are counted by the calendar.
//
// cycle_phase.dart counted days with `DateTime(today).difference(start)
// .inDays` and stepped dates with `start.add(Duration(days: n))` — 24-hour
// units. Across a clock change (local_day.dart: "a 24-hour step is not a
// day"):
//  * spring forward — last period 2026-03-04, opened 2026-03-09: 5 days less
//    an hour, so inDays 4: "Day 5 · Menstrual", where Day 6 · Follicular is
//    right;
//  * fall back — last period 2026-10-20 (28-day cycle): the next period was
//    `start + 28×24 h` = 2026-11-16 23:00, so on 16 November the screen said
//    "Period expected today", a day early; 17 November is right.
// Days are now counted on UTC-midnight copies and dates stepped by the
// calendar, as M18 · DST / STREAK / WEEK did elsewhere; `now` is injectable
// (F-16's direction).
//
// The dated cases can fail only in a zone with the 2026 US clock changes, so
// they run under TZ=America/New_York (dstPremise skips them, saying so, in a
// zone without; it FAILS if New York was asked for and not honoured). The
// source guard is zone-independent. HOW TO SEE IT FAIL: cycle_phase.dart from
// cplus-run/mission18/before_copies/sweepAW/ (failfirst/m18_aw1_*.log).

void main() {
  tearDown(() => localDayClock = DateTime.now);

  group('across a clock change (TZ=America/New_York)', () {
    test('spring forward: 2026-03-04 → 2026-03-09 is Day 6 · Follicular', () {
      dstPremise();
      final s = computeCycleStatus(
          lastPeriodStart: DateTime(2026, 3, 4),
          cycleLength: 28,
          periodLength: 5,
          now: DateTime(2026, 3, 9, 12));
      expect(s.cycleDay, 6,
          reason: 'THE defect: 5 days less an hour was counted as 4');
      expect(s.phase, CyclePhase.follicular);
    });

    test(
        'fall back: the next period after 2026-10-20 (28 days) is 17 Nov, '
        'and on 16 Nov it is 1 day away — not "expected today"', () {
      dstPremise();
      final s = computeCycleStatus(
          lastPeriodStart: DateTime(2026, 10, 20),
          cycleLength: 28,
          periodLength: 5,
          now: DateTime(2026, 11, 16, 9));
      expect(s.cycleDay, 28);
      expect(s.nextPeriodStart, DateTime(2026, 11, 17),
          reason: 'THE defect: start + 28×24 h is 16 Nov 23:00');
      localDayClock = () => DateTime(2026, 11, 16, 9);
      expect(s.daysUntilNextPeriod, 1);
    });

    test('fall back: the fertile window is on calendar days', () {
      dstPremise();
      // Cycle start 2026-10-20, ovulation day 14: window = start+11..start+15.
      final s = computeCycleStatus(
          lastPeriodStart: DateTime(2026, 10, 20),
          cycleLength: 28,
          periodLength: 5,
          now: DateTime(2026, 11, 3, 9));
      expect(s.fertileStart, DateTime(2026, 10, 31));
      expect(s.fertileEnd, DateTime(2026, 11, 4),
          reason: 'THE defect: start + 15×24 h is 3 Nov 23:00');
    });
  });

  group('control: any zone', () {
    test('a day inside one cycle, away from a clock change', () {
      final s = computeCycleStatus(
          lastPeriodStart: DateTime(2026, 6, 1),
          cycleLength: 28,
          periodLength: 5,
          now: DateTime(2026, 6, 13, 8));
      expect(s.cycleDay, 13);
      expect(s.phase, CyclePhase.ovulation);
      expect(s.nextPeriodStart, DateTime(2026, 6, 29));
      localDayClock = () => DateTime(2026, 6, 13, 8);
      expect(s.daysUntilNextPeriod, 16);
    });

    test('an un-logged new cycle wraps by the cycle length', () {
      final s = computeCycleStatus(
          lastPeriodStart: DateTime(2026, 6, 1),
          cycleLength: 28,
          periodLength: 5,
          now: DateTime(2026, 7, 1, 8));
      expect(s.cycleDay, 3);
      expect(s.nextPeriodStart, DateTime(2026, 7, 27));
    });
  });

  test(
      'source guard: no 24-hour step and no local-time difference in '
      'cycle_phase.dart', () {
    final src = File('lib/features/womens_health/domain/cycle_phase.dart')
        .readAsLinesSync()
        .map((l) => l.split('//').first)
        .join('\n');
    expect(src.contains('Duration(days'), isFalse,
        reason: 'a 24-hour step is not a calendar day across a clock change');
    expect(src.contains('DateTime.now()'), isFalse,
        reason: 'today comes from the injected now / localDayClock');
    expect(RegExp(r'DateTime\([^)]*\)\s*\.difference').hasMatch(src), isFalse,
        reason: 'a difference of local midnights is 23 or 25 h across a '
            'clock change; count on UTC-midnight copies');
  });
}
