import 'dart:io';

import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · CN-6 · the photo streak across a clock change.
//
// A day back was `subtract(Duration(days: 1))`: 24 hours. Around a clock
// change a local day is 23 or 25 hours, so
//  * spring forward: from 00:30 the day after, 24 h back lands on 23:30 two
//    days back — the day of the change is skipped (and, without a photo on
//    the day before it, the streak breaks there);
//  * fall back: from 23:30 on the day of the change, 24 h back is 00:30 the
//    same day — it is counted twice.
// The step is now a calendar day. The cases are dated on the 2026 US changes
// (8 March, 1 November): in a zone without them (UTC) they are ordinary days
// and pass with either step, so the evidence is run under
// TZ=America/New_York (cn6/cn6_unit_postfix_new_york.log). The pre-fix step,
// copied verbatim into a probe, gives 2 and 3 under that zone
// (failfirst/m17_cn6_prefix.log).
//
// Pure function. Not mocked.

Map<String, dynamic> _at(DateTime local) =>
    {'logged_at': local.toUtc().toIso8601String()};

/// Zones that keep the US clock changes (second Sunday of March, first Sunday
/// of November), in the spellings a run is likely to ask for. Not every such
/// zone: one not listed is skipped, never failed.
const _keepsUsClockChanges = {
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

void main() {
  final hasUsDst = DateTime(2026, 3, 7).timeZoneOffset !=
      DateTime(2026, 3, 9).timeZoneOffset;

  test(
      'the zone these ran in (${DateTime(2026, 3, 9).timeZoneName}) '
      '${hasUsDst ? 'has' : 'does NOT have'} the 2026 US clock changes', () {
    // Mission 18 · R4-F2: this was a record that could not fail
    // (`isA<bool>()`). It now checks what the record is for: a run that asks
    // for a US zone gets its clock changes, so the two cases below run there
    // and are not skipped unnoticed (a TZ the platform ignores would read UTC).
    //
    // M18 · T-5 (test review): only zones that KEEP the US clock changes are
    // checked. "America/*" and "US/*" included Phoenix, Hawaii, Puerto Rico,
    // Regina, Bogota, Mexico City…, which have none: a run there failed,
    // naming a platform problem that did not exist. A leading ':' (POSIX) is
    // read as the name after it.
    final asked = Platform.environment['TZ'] ?? '';
    final tz = asked.startsWith(':') ? asked.substring(1) : asked;
    if (_keepsUsClockChanges.contains(tz)) {
      expect(hasUsDst, isTrue,
          reason: 'TZ=$tz was asked for, but the 2026 US changes are not '
              'seen: the clock-change cases would be skipped');
    } else {
      markTestSkipped('TZ is not a zone with the US clock changes '
          '(${tz.isEmpty ? 'unset' : tz}): nothing to check, the '
          'clock-change cases say why they skip');
    }
  });

  // Review of CN-6 (progress review F4): in a zone without the clock changes
  // these two pass with either step, so they would hide a return to the
  // 24-hour step. There they are skipped, saying why, not counted as passed.
  final needsDst = hasUsDst
      ? false
      : 'needs the 2026 US clock changes (TZ=America/New_York): '
          'in ${DateTime(2026, 3, 9).timeZoneName} it passes with either step';

  group('across a clock change', () {
    test('spring forward: 7, 8 and 9 March, read at 00:30 on the 9th, is 3',
        skip: needsDst, () {
      final logs = [
        _at(DateTime(2026, 3, 7, 12)),
        _at(DateTime(2026, 3, 8, 12)),
        _at(DateTime(2026, 3, 9, 0, 10)),
      ];
      expect(photoStreakDays(logs, now: DateTime(2026, 3, 9, 0, 30)), 3,
          reason: 'THE defect: the 8th was skipped (9th, then 7th): 2');
    });

    test('fall back: 31 October and 1 November, read at 23:30 on the 1st, is 2',
        skip: needsDst, () {
      final logs = [
        _at(DateTime(2026, 10, 31, 12)),
        _at(DateTime(2026, 11, 1, 12)),
      ];
      expect(photoStreakDays(logs, now: DateTime(2026, 11, 1, 23, 30)), 2,
          reason: 'THE defect: the 1st was counted twice, so 3');
    });
  });

  group('as before', () {
    final now = DateTime(2026, 12, 6, 18);
    test('no photos: 0', () => expect(photoStreakDays(const [], now: now), 0));
    test('today only: 1', () {
      expect(photoStreakDays([_at(DateTime(2026, 12, 6, 9))], now: now), 1);
    });
    test('none today: 0, whatever came before', () {
      expect(
          photoStreakDays([
            _at(DateTime(2026, 12, 5, 9)),
            _at(DateTime(2026, 12, 4, 9)),
          ], now: now),
          0);
    });
    test('a gap ends it', () {
      expect(
          photoStreakDays([
            _at(DateTime(2026, 12, 6, 9)),
            _at(DateTime(2026, 12, 5, 9)),
            _at(DateTime(2026, 12, 3, 9)),
          ], now: now),
          2);
    });
    test('three angles a day count one day each', () {
      expect(
          photoStreakDays([
            for (final d in [6, 5])
              for (final m in [0, 1, 2]) _at(DateTime(2026, 12, d, 9, m)),
          ], now: now),
          2);
    });
    test('created_at when logged_at is missing; unreadable rows are skipped',
        () {
      expect(
          photoStreakDays([
            {
              'logged_at': null,
              'created_at': DateTime(2026, 12, 6, 9).toUtc().toIso8601String()
            },
            {'logged_at': 'not a date'},
            {'logged_at': null, 'created_at': null},
            _at(DateTime(2026, 12, 5, 9)),
          ], now: now),
          2);
    });
    test('across a month and a year end', () {
      final logs = [
        _at(DateTime(2027, 1, 1, 9)),
        _at(DateTime(2026, 12, 31, 9)),
        _at(DateTime(2026, 12, 30, 9)),
      ];
      expect(photoStreakDays(logs, now: DateTime(2027, 1, 1, 20)), 3);
    });
  });
}
