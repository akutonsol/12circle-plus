import 'dart:io';

import 'package:circle_fitness/features/notifications/domain/notification_groups.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/dst_premise.dart';

// M18 · SA-2 (sweep SETTINGS_ACCOUNT_NOTIFICATIONS; the BK-6 / DST class).
//
// `groupFor` counted days as `today.difference(d).inDays` between two LOCAL
// midnights. The night the clocks go forward, yesterday's midnight is only 23
// hours before today's, `inDays` is 0, and yesterday's notifications were
// listed under "Today". It now counts calendar days.
//
// HOW TO SEE IT FAIL: run with `TZ=America/New_York` (the gates do). In a zone
// with no clock change on these dates the two agree; the premise says which
// zone ran. The source guard at the end holds in any zone.

void main() {
  test('the day after the clocks go forward: yesterday is not Today', () {
    dstPremise();
    expect(groupFor(DateTime(2026, 3, 8, 20), now: DateTime(2026, 3, 9, 9)),
        NotificationGroup.earlierThisWeek);
  });

  test('a week after the clocks go forward: the seventh day is older', () {
    dstPremise();
    expect(groupFor(DateTime(2026, 3, 2, 20), now: DateTime(2026, 3, 9, 9)),
        NotificationGroup.older,
        reason: 'seven calendar days back is not "this week"');
  });

  test('control: same day, yesterday and a week back in June', () {
    final now = DateTime(2026, 6, 10, 9);
    expect(
        groupFor(DateTime(2026, 6, 10, 1), now: now), NotificationGroup.today);
    expect(groupFor(DateTime(2026, 6, 9, 23), now: now),
        NotificationGroup.earlierThisWeek);
    expect(groupFor(DateTime(2026, 6, 4, 12), now: now),
        NotificationGroup.earlierThisWeek);
    expect(
        groupFor(DateTime(2026, 6, 3, 12), now: now), NotificationGroup.older);
  });

  // Zone-independent (CI runs in UTC). Source scan, as
  // m18_habit_streak_calendar_days_test.dart. Not mocked.
  test('groupFor does not count days with inDays between local midnights', () {
    final src =
        File('lib/features/notifications/domain/notification_groups.dart')
            .readAsStringSync();
    final start = src.indexOf('NotificationGroup groupFor(');
    expect(start, isNot(-1), reason: 'premise: groupFor is in the file');
    final end = src.indexOf('\n}\n', start);
    final body = src.substring(start, end);
    // The days between two LOCAL midnights are 23 or 25 hours across a clock
    // change; between the same dates as UTC they are always 24.
    expect(body, contains('DateTime.utc(n.year, n.month, n.day)'),
        reason: 'count calendar days (UTC dates), not local midnights');
    expect(body, contains('DateTime.utc(c.year, c.month, c.day)'));
  });
}
