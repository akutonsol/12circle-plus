import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Mission 18 · review_post PT-2 · the premise of the clock-change tests.
///
/// Their dated cases can only fail in a zone with the 2026 US changes
/// (2026-03-08 and 2026-11-01); in the host zone (America/Jamaica) and in CI
/// (UTC) the old 24-hour step and the calendar day agree, so they pass on old
/// code too. Each such file also has a zone-independent source guard.
bool dstHere() =>
    DateTime(2026, 11, 2).difference(DateTime(2026, 11, 1)) !=
        const Duration(days: 1) ||
    DateTime(2026, 3, 9).difference(DateTime(2026, 3, 8)) !=
        const Duration(days: 1);

/// Zones that keep the US clock changes, in the spellings a run is likely to
/// ask for (as m17_photo_streak_days_test.dart, T-5). One not listed is
/// skipped, never failed.
const keepsUsClockChanges = {
  'America/New_York',
  'America/Chicago',
  'America/Denver',
  'America/Los_Angeles',
  'America/Anchorage',
  'America/Detroit',
  'America/Boise',
  'America/Indiana/Indianapolis',
  'America/Kentucky/Louisville',
  'America/Juneau',
  'America/Nome',
  'America/Adak',
  'US/Eastern',
  'US/Central',
  'US/Mountain',
  'US/Pacific',
  'US/Alaska',
  'EST5EDT',
  'CST6CDT',
  'MST7MDT',
  'PST8PDT',
};

/// Skips (and says so) in a zone without those changes — unless the run asked
/// for a zone that keeps them, where a missing change means the zone was not
/// honoured and the dated cases below prove nothing: then it FAILS.
///
/// M18 · FT-11: was New York only, spelled exactly; `US/Eastern`,
/// `America/Chicago` or a POSIX `:America/New_York` that was not honoured
/// skipped silently. A leading ':' is read as the name after it.
void dstPremise() {
  if (dstHere()) return;
  final asked = Platform.environment['TZ'] ?? '';
  final tz = asked.startsWith(':') ? asked.substring(1) : asked;
  if (keepsUsClockChanges.contains(tz)) {
    fail('TZ=$asked was asked for, but this process sees no clock '
        'change on 2026-03-08 / 2026-11-01: the zone was not honoured');
  }
  markTestSkipped('no DST change on 2026-03-08 / 2026-11-01 in this zone '
      '(${DateTime(2026, 6, 1).timeZoneName}): the dated checks pass on the '
      'old code too. Run with TZ=America/New_York.');
}
