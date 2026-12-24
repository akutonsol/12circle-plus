import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_columns.dart';
import 'package:circle_fitness/features/checkins/domain/coach_review_queue.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 4 · batch X3 · NUM-02 (REVIEW_I4_NUMERIC), the shared
// reader: a check-in's energy or sleep that is not a finite number is unknown.
//
// `weekly_checkins.sleep_hours` (and `energy_level`, and the legacy columns)
// are read through `checkin_columns.dart`'s `_asNum`, which used
// `num.tryParse`. That parses "NaN" and "Infinity" — PostgREST's spelling of a
// stored NaN / ±Infinity (F1) — into a NaN / infinite number, and a 1e400 is
// decoded as double.infinity (F2). Every reader then did arithmetic on it: the
// review queue's `reviewStats` called `.round()` on an infinite sleep and
// threw (UnsupportedError), the review screen printed "Avg Sleep NaN hrs",
// `.toInt()` on a NaN energy threw.
//
// A value that is not finite is now null — the helper's documented "unknown"
// (checkin_columns.dart) — and recorded (finiteNumberOrNull). A finite value is
// returned exactly as before, int or double. No wording changed.
//
// HOW TO SEE IT FAIL: checkin_columns.dart from
// cplus-run/mission24/impl/I4_X3/before/.

void main() {
  final reported = <String>[];
  setUp(() {
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
  });
  tearDown(resetFailureSink);

  group('checkinSleepHours / checkinEnergy', () {
    for (final (label, v) in [
      ('"NaN"', 'NaN'),
      ('"Infinity"', 'Infinity'),
      ('"-Infinity"', '-Infinity'),
      ('1e400 (decoded as double.infinity)', double.infinity),
      ('double.nan', double.nan),
    ]) {
      test('THE defect: $label is unknown (null), and recorded', () {
        expect(checkinSleepHours({'sleep_hours': v}), isNull,
            reason: 'THE defect: read as a non-finite number');
        expect(checkinEnergy({'energy_level': v}), isNull,
            reason: 'THE defect: read as a non-finite number');
        expect(checkinSleepHours({'sleep_hours_avg': v}), isNull,
            reason: 'the legacy column too');
        expect(reported, isNotEmpty);
        expect(reported.toSet(), {'finiteNumberOrNull'});
      });
    }

    test('control: finite values are returned exactly as before', () {
      expect(checkinSleepHours({'sleep_hours': 7}), 7);
      expect(checkinSleepHours({'sleep_hours': 7}), isA<int>(),
          reason: 'an int stays an int ("7h", not "7.0h", where printed)');
      expect(checkinSleepHours({'sleep_hours': 7.5}), 7.5);
      expect(checkinSleepHours({'sleep_hours': '6.25'}), 6.25);
      expect(checkinSleepHours({'sleep_hours': '6'}), isA<int>());
      expect(checkinEnergy({'energy_level': 4}), 4);
      expect(checkinEnergy({'energy': 3}), 3, reason: 'legacy fallback');
      expect(checkinSleepHours({'sleep_hours_avg': 8}), 8,
          reason: 'legacy fallback');
      expect(checkinSleepHours(<String, dynamic>{}), isNull);
      expect(checkinSleepHours({'sleep_hours': 'seven'}), isNull);
      expect(reported, isEmpty, reason: 'nothing unreadable was read');
    });
  });

  test(
      'X3b · F4: the record names the table, the column read and the row '
      '(finiteNumberOrNull\'s `what`)', () {
    final errors = <String>[];
    setFailureSink((f) => errors.add('${f.error}'));
    checkinSleepHours({'id': 'w1', 'sleep_hours': 'NaN'});
    checkinSleepHours({'id': 'w2', 'sleep_hours_avg': 'Infinity'});
    checkinEnergy({'id': 'w3', 'energy_level': double.infinity});
    checkinEnergy({'id': 'w4', 'energy': 'NaN'});
    expect(errors, hasLength(4));
    expect(errors[0], contains('weekly_checkins.sleep_hours w1 '));
    expect(errors[1], contains('weekly_checkins.sleep_hours_avg w2 '));
    expect(errors[2], contains('weekly_checkins.energy_level w3 '));
    expect(errors[3], contains('weekly_checkins.energy w4 '));
  });

  group('reviewStats (the review queue\'s header stats)', () {
    test(
        'THE defect: an infinite sleep ("Infinity", or 1e400) is no Sleep '
        'stat — it threw', () {
      for (final v in ['Infinity', double.infinity]) {
        final stats = reviewStats({'id': 'a', 'sleep_hours': v});
        expect(stats.map((s) => s.label), isNot(contains('Sleep')),
            reason: 'THE defect: `.round()` on Infinity threw');
      }
    });

    test('a NaN sleep or energy is no stat, never "NaN"', () {
      final stats =
          reviewStats({'id': 'a', 'sleep_hours': 'NaN', 'energy_level': 'NaN'});
      expect(stats, isEmpty);
    });

    test('control: readable values give the same stats as before', () {
      final stats = reviewStats({
        'id': 'a',
        'energy_level': 4,
        'sleep_hours': 7.5,
        'compliance_percent': 92,
      });
      expect([for (final s in stats) '${s.label}: ${s.value}'],
          ['Energy: 4 of 5', 'Sleep: 7.5 h avg', 'Nutrition: 92%']);
      expect(reported, isEmpty);
    });
  });
}
