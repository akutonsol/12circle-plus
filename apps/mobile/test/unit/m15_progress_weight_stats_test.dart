import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// M15 · the Weight tab's two computed figures, on their own.
//
//  * weightChartPoints: the chart with exactly ONE weigh-in drew a made-up
//    six-point rising curve. One weigh-in is one point.
//  * weeklyAverageKg: "WEEKLY AVG" was the mean of the last seven ENTRIES,
//    whatever their dates, or the current weight when there were fewer than
//    seven. It is the mean of the weigh-ins logged in the last seven days, and
//    none (null, drawn "--") when there were none.
//
// The screen's own use of both is in test/widget/m15_progress_weight_tab_test.dart.

Map<String, dynamic> _log(double kg, DateTime at) =>
    {'weight_kg': kg, 'logged_at': at.toUtc().toIso8601String()};

void main() {
  group('weightChartPoints', () {
    const size = Size(300, 120);

    test('one weigh-in is one point, not an invented trend', () {
      final points = weightChartPoints(const [80.0], size);
      expect(points, hasLength(1));
      expect(points.single.dx, inInclusiveRange(0, size.width));
      expect(points.single.dy, inInclusiveRange(0, size.height));
    });

    test('no weigh-in is no point', () {
      expect(weightChartPoints(const [], size), isEmpty);
    });

    test('CONTROL: n weigh-ins are n points, oldest left, latest right', () {
      final points = weightChartPoints(const [90.0, 85.0, 80.0], size);
      expect(points, hasLength(3));
      expect(points.first.dx, 0);
      expect(points.last.dx, size.width);
      expect(points.last.dy, greaterThan(points.first.dy),
          reason: 'a falling weight draws lower');
    });
  });

  group('weeklyAverageKg', () {
    final now = DateTime(2026, 12, 5, 9);

    test('80, 82 and 84 kg within the last seven days average 82.0', () {
      final avg = weeklyAverageKg([
        _log(84, now.subtract(const Duration(hours: 1))),
        _log(82, now.subtract(const Duration(days: 3))),
        _log(80, now.subtract(const Duration(days: 6))),
      ], now);
      expect(avg, closeTo(82.0, 1e-9));
    });

    test('a weigh-in ten days old is not this week', () {
      final avg = weeklyAverageKg([
        _log(84, now.subtract(const Duration(hours: 1))),
        _log(82, now.subtract(const Duration(days: 3))),
        _log(80, now.subtract(const Duration(days: 6))),
        _log(100, now.subtract(const Duration(days: 10))),
      ], now);
      expect(avg, closeTo(82.0, 1e-9));
    });

    test('seven entries spread over two months are not a week', () {
      final avg = weeklyAverageKg([
        _log(90, now.subtract(const Duration(days: 2))),
        for (var i = 1; i <= 6; i++)
          _log(70, now.subtract(Duration(days: 8 * i + 2))),
      ], now);
      expect(avg, 90.0);
    });

    test('nothing logged in the last seven days: no average', () {
      expect(weeklyAverageKg([_log(80, now.subtract(const Duration(days: 8)))], now),
          isNull);
      expect(weeklyAverageKg(const [], now), isNull);
    });
  });

}
