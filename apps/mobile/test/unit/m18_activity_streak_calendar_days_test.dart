import 'dart:io';

import 'package:circle_fitness/features/dashboard/domain/dashboard_provider.dart'
    show scoreStreakFrom;
import 'package:flutter_test/flutter_test.dart';

import '../support/dst_premise.dart';

// M18 BK-6 (same class as M18-STREAK, CN-6, M18-DST, CL-2).
//
// Activity's day streak (`streakProvider`, its only reader is Activity's
// streak card) is the run of consecutive days with a score, ending today or
// yesterday. It walked back from `DateTime.now()` measuring gaps with
// `difference(...).inDays`, and `score_date` is a calendar date. Across a
// clock change a 24-hour gap is not a day:
//
//   * 2026-11-02 23:30 New York (the evening after the clocks go back), rows
//     Oct 30, 31 and Nov 1: Nov 1 00:00 EDT is 48.5 h back, `inDays` = 2, and
//     a live 3-day streak read 0 ("Start today!");
//   * 2026-03-09 00:30 (the night after the clocks go forward), rows Mar 6 and
//     Mar 7, nothing on Mar 8: the gap is 47.5 h, `inDays` = 1, and a streak
//     broken on Mar 8 read 2.
//
// HOW TO SEE IT FAIL: run with `TZ=America/New_York` (the gates do). The
// source guard at the end bites in any zone.

void main() {
  test('the evening after the clocks go back: a live streak is not lost', () {
    dstPremise();
    expect(
        scoreStreakFrom(['2026-11-01', '2026-10-31', '2026-10-30'],
            DateTime(2026, 11, 2, 23, 30)),
        3);
  });

  test('the night after the clocks go forward: a missed day ends the streak',
      () {
    dstPremise();
    expect(
        scoreStreakFrom(
            ['2026-03-07', '2026-03-06'], DateTime(2026, 3, 9, 0, 30)),
        0);
  });

  test('today scored: counted from today', () {
    expect(
        scoreStreakFrom(['2026-06-15', '2026-06-14', '2026-06-13'],
            DateTime(2026, 6, 15, 21)),
        3);
  });

  test('today not scored yet: the streak ends yesterday', () {
    expect(
        scoreStreakFrom(['2026-06-14', '2026-06-13'], DateTime(2026, 6, 15, 9)),
        2);
  });

  test('a gap ends it; neither today nor yesterday is 0; none is 0', () {
    expect(
        scoreStreakFrom(
            ['2026-06-15', '2026-06-14', '2026-06-12'], DateTime(2026, 6, 15)),
        2);
    expect(scoreStreakFrom(['2026-06-13'], DateTime(2026, 6, 15)), 0);
    expect(scoreStreakFrom(const [], DateTime(2026, 6, 15)), 0);
  });

  test('across a year boundary', () {
    expect(
        scoreStreakFrom(['2027-01-01', '2026-12-31', '2026-12-30'],
            DateTime(2027, 1, 1, 20)),
        3);
  });

  // Zone-independent (CI runs in UTC). A source scan, not mocked.
  test('the walk steps by calendar day, never by a 24-hour difference', () {
    final src = File('lib/features/dashboard/domain/dashboard_provider.dart')
        .readAsStringSync();
    final start = src.indexOf('int scoreStreakFrom(');
    expect(start, isNot(-1), reason: 'premise: scoreStreakFrom is in the file');
    final body = src.substring(start, src.indexOf('\n}\n', start));
    expect(body.contains('.difference('), isFalse);
    expect(body.contains('inDays'), isFalse);
    expect(body.contains('Duration('), isFalse);
    final provider = src.substring(src.indexOf('final streakProvider'));
    expect(provider.substring(0, provider.indexOf('\n});\n')),
        contains('scoreStreakFrom('),
        reason: 'premise: the provider walks with scoreStreakFrom');
  });
}
