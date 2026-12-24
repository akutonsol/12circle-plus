import 'dart:io';

import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart'
    show mealStripDays;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/dst_premise.dart';
import '../support/row_checking_postgrest.dart';

// M18 · CL-2 (completeness sweep, workouts / progress / nutrition).
//
// "The day is the user's own: local midnight to local midnight"
// (nutrition_service.dart). The windows were built as `start + 24 h`, and the
// Meals date strip stepped back from today in 24 h units. On a day with a DST
// change neither is a calendar day:
//
//   * 2026-11-01 (New York, 25 h): the window ended at 23:00, so a meal logged
//     23:00–24:00 belonged to no day;
//   * 2026-03-08 (New York, 23 h): the window ran to 01:00 on the 9th, so a
//     00:00–01:00 meal counted on two days;
//   * the strip, across a spring-forward change, landed each earlier day at
//     23:00 of the date before: one date shown twice, one skipped.
//
// HOW TO SEE IT FAIL: run with `TZ=America/New_York` (the gates do). In a zone
// with no DST change on these dates the 24 h step and the calendar day agree,
// so the old code passes too; the premise test says which zone ran.

const _uid = '00000000-0000-4000-8000-0000000000c2';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Every `logged_at` filter sent to `nutrition_logs`.
  final filters = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/nutrition_logs')) {
      filters.addAll(request.url.queryParametersAll['logged_at'] ?? const []);
    }
    return super.send(request);
  }
}

DateTime _bound(List<String> filters, String op) => DateTime.parse(filters
        .singleWhere((f) => f.startsWith('$op.'))
        .substring(op.length + 1))
    .toUtc();

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(server.filters.clear);

  // review_post PT-2: fails, not skips, when New York was asked for and not
  // honoured.
  test('premise: this zone has a DST change on the dates below', dstPremise);

  // review_post PT-2 · zone-independent: in the host zone and in CI (UTC) the
  // dated cases pass on the old 24-hour step too. This holds the code to the
  // calendar form in any zone. Source scan, as
  // m18_photo_streak_step_guard_test.dart. Not mocked.
  test(
      'the day windows and the strip step by calendar day, never by a '
      'Duration', () {
    final svc = File('lib/features/nutrition/data/nutrition_service.dart')
        .readAsStringSync();
    final day = svc.indexOf('static (DateTime, DateTime) _localDay(');
    expect(day, isNot(-1), reason: 'premise: _localDay is in the file');
    expect(svc.substring(day, svc.indexOf(');', day)),
        isNot(contains('Duration')));
    expect(RegExp(r'_localDay\(').allMatches(svc).length, 4,
        reason: 'the definition and its three uses (today, a date, totals)');
    expect(svc, isNot(contains('Duration(days:')));
    expect(svc, isNot(contains('Duration(hours: 24')));

    final meals =
        File('lib/features/nutrition/presentation/meals_dashboard_screen.dart')
            .readAsStringSync();
    final strip = meals.indexOf('List<DateTime> mealStripDays(');
    expect(strip, isNot(-1), reason: 'premise: mealStripDays is in the file');
    expect(meals.substring(strip, meals.indexOf(';', strip)),
        isNot(contains('Duration')));
    expect(meals, contains('_days = mealStripDays('));
  });

  group("a day's meals are read from local midnight to the next", () {
    test('the 25-hour day (DST ends) reaches midnight, not 23:00', () async {
      await NutritionService().getLogsForDate(DateTime(2026, 11, 1, 15));
      expect(_bound(server.filters, 'gte'), DateTime(2026, 11, 1).toUtc());
      expect(_bound(server.filters, 'lt'), DateTime(2026, 11, 2).toUtc(),
          reason: 'a meal at 23:30 on Nov 1 must belong to Nov 1 (the window '
              'ended at 23:00 and it belonged to no day)');
    });

    test('the 23-hour day (DST starts) ends at midnight, not 01:00', () async {
      await NutritionService().getLogsForDate(DateTime(2026, 3, 8, 15));
      expect(_bound(server.filters, 'gte'), DateTime(2026, 3, 8).toUtc());
      expect(_bound(server.filters, 'lt'), DateTime(2026, 3, 9).toUtc(),
          reason: 'a meal at 00:30 on Mar 9 must not also count on Mar 8');
    });

    test('control: an ordinary day is unchanged', () async {
      await NutritionService().getLogsForDate(DateTime(2026, 6, 10, 9));
      expect(_bound(server.filters, 'gte'), DateTime(2026, 6, 10).toUtc());
      expect(_bound(server.filters, 'lt'), DateTime(2026, 6, 11).toUtc());
    });
  });

  group('the Meals date strip', () {
    test('across the spring change, every date appears once, at midnight', () {
      final days = mealStripDays(DateTime(2026, 4, 1, 15), 120);
      expect(days, hasLength(121));
      expect(days.last, DateTime(2026, 4, 1));
      expect(days.first, DateTime(2025, 12, 2));
      for (final d in days) {
        expect((d.hour, d.minute), (0, 0), reason: '$d is not a midnight');
      }
      for (var i = 1; i < days.length; i++) {
        final a = days[i - 1], b = days[i];
        expect(
            DateTime.utc(b.year, b.month, b.day)
                .difference(DateTime.utc(a.year, a.month, a.day)),
            const Duration(days: 1),
            reason: '$a is followed by $b');
      }
      expect(days, contains(DateTime(2026, 3, 8)),
          reason: 'Mar 8 was skipped (and Mar 7 shown twice)');
    });

    test('control: within one season the strip is unchanged', () {
      final days = mealStripDays(DateTime(2026, 7, 20, 8), 5);
      expect(days, [
        for (var d = 15; d <= 20; d++) DateTime(2026, 7, d),
      ]);
    });
  });
}
