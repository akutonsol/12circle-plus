import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 18 · R4-F1 / PN-F4 of the Mission 17 reviews: the two clock-change
// cases of m17_photo_streak_days_test.dart are skipped unless the zone has the
// 2026 US changes (TZ=America/New_York). CI runs in UTC, so in CI nothing
// would notice a return to the 24-hour step (`subtract(Duration(days: 1))`),
// which skips or double-counts a day around a clock change (CN-6).
//
// A Dart process cannot change its own local zone, so this guards the step
// itself, in any zone: `photoStreakDays` must step back by CALENDAR day
// (`DateTime(y, m, d - n)`), never by a Duration. The behaviour under a real
// clock change stays proved by the zone-dependent cases (run with
// TZ=America/New_York: mission18/final/photo_streak_tz_new_york.log).
//
// Source scan, as coach_nutrition_save_guard_test.dart. Not mocked.
// HOW TO SEE IT FAIL: failfirst/m18_dst_guard_mutant_24h_step.log.

String _body(String source, String signature) {
  final start = source.indexOf(signature);
  expect(start, isNot(-1), reason: 'premise: $signature is in the file');
  // The body's brace, not the named parameters' (`{DateTime? now}`).
  final open = source.indexOf(') {', start) + 2;
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '{') depth++;
    if (source[i] == '}' && --depth == 0) return source.substring(open, i + 1);
  }
  fail('unbalanced braces after $signature');
}

void main() {
  String body_() => _body(
      File('lib/features/progress/presentation/progress_screen.dart')
          .readAsStringSync(),
      'int photoStreakDays(');

  test('photoStreakDays steps back by calendar day, never by a Duration', () {
    final body = body_();
    expect(body, isNot(contains('Duration(')),
        reason: 'a Duration step is 24 hours: around a clock change a local '
            'day is 23 or 25 hours, so a day is skipped or counted twice');
    expect(body, isNot(contains('.subtract(')));
    expect(body, isNot(contains('.add(')));
    expect(body, contains('today.day - streak'),
        reason: 'the calendar step: DateTime(y, m, d - n) is local midnight '
            'n days back, whatever the day lengths');
  });

  test('premise: the guard reads the function, not an empty match', () {
    final body = body_();
    expect(body, contains('days.contains('));
    expect(body.length, greaterThan(100));
  });
}
