// J9 · the weekly check-in's week number (P5 app-journey audit, P3).
//
// The row is keyed by its week (`week_start_date`, the Monday), but its
// `week_number` was computed from the day the client submitted, in that day's
// calendar year. The week of Monday 2026-12-28 runs into 2027, so the same
// check-in was "Week 53" when sent on the Monday and "Week 1" when sent (or
// re-sent) on the Friday -- the coach's review and the submission notice then
// named different weeks for one row. The number is now the ISO-8601 week of
// the week's own Monday: one number per week, the same on every day of it.
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('every day of the week that crosses into 2027 is the same week', () {
    for (var d = 28; d <= 34; d++) {
      final day = DateTime(2026, 12, d, 9, 30); // 2026-12-28 .. 2027-01-03
      final info = checkinWeekInfo(day);
      expect(info.weekStart, DateTime(2026, 12, 28), reason: '$day');
      expect(info.weekNumber, 53, reason: 'THE defect: $day was numbered by its own year');
    }
  });

  test('the first week of 2027 is week 1', () {
    expect(checkinWeekInfo(DateTime(2027, 1, 4)).weekNumber, 1);
    expect(checkinWeekInfo(DateTime(2027, 1, 10, 23, 59)).weekNumber, 1);
    expect(checkinWeekInfo(DateTime(2027, 1, 11)).weekNumber, 2);
  });

  test('2026 is numbered as before (no existing row changes meaning)', () {
    int old(DateTime date) {
      final jan1 = DateTime(date.year, 1, 1);
      return ((date.difference(jan1).inDays + jan1.weekday - 1) / 7).floor() + 1;
    }

    for (var day = DateTime(2026, 1, 5); day.isBefore(DateTime(2026, 12, 28));
        day = day.add(const Duration(days: 1))) {
      expect(checkinWeekInfo(day).weekNumber, old(day), reason: '$day');
    }
  });

  test('the week starts on its Monday at midnight', () {
    final info = checkinWeekInfo(DateTime(2026, 12, 9, 18)); // a Wednesday
    expect(info.weekStart, DateTime(2026, 12, 7));
    expect(info.weekNumber, 50);
  });

  test('a year whose 1 January is a Sunday or a Monday', () {
    // 2023-01-01 is a Sunday: it belongs to the last week of 2022.
    expect(checkinWeekInfo(DateTime(2023, 1, 1)).weekStart, DateTime(2022, 12, 26));
    expect(checkinWeekInfo(DateTime(2023, 1, 1)).weekNumber, 52);
    expect(checkinWeekInfo(DateTime(2023, 1, 2)).weekNumber, 1);
    // 2029-01-01 is a Monday.
    expect(checkinWeekInfo(DateTime(2029, 1, 1)).weekNumber, 1);
  });
}
