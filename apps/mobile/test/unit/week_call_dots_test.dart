// J9 · the check-in week strip's call dots (P5 app-journey audit, P3).
import 'package:circle_fitness/features/checkins/presentation/checkin_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final wednesday = DateTime(2026, 12, 9, 14); // week of Mon 2026-12-07

  test('a call in a later month does not light this week\'s day with the same number', () {
    final dots = weekCallDots(wednesday, [DateTime(2027, 1, 8, 10)]);
    expect(dots, List.filled(7, false),
        reason: 'THE defect: 8 January lit Tuesday 8 December');
  });

  test('a call this week lights its own day', () {
    final dots = weekCallDots(wednesday, [DateTime(2026, 12, 10, 18, 30)]);
    expect(dots, [false, false, false, true, false, false, false]);
  });

  test('a call next week lights nothing', () {
    expect(weekCallDots(wednesday, [DateTime(2026, 12, 14, 9)]), List.filled(7, false));
  });

  test('a week that crosses into the new year', () {
    final dots = weekCallDots(DateTime(2026, 12, 30), [
      DateTime(2027, 1, 2, 9), // Saturday of the same week
      DateTime(2027, 12, 28, 9), // a year later, same day-of-month as Monday
    ]);
    expect(dots, [false, false, false, false, false, true, false]);
  });

  test('Monday and Sunday bound the week', () {
    final dots = weekCallDots(wednesday, [
      DateTime(2026, 12, 7, 0, 0),
      DateTime(2026, 12, 13, 23, 59),
      DateTime(2026, 12, 6, 23, 59),
    ]);
    expect(dots, [true, false, false, false, false, false, true]);
  });
}
