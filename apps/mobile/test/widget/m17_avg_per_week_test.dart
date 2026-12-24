import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_day.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 17 · WK-8 · the coach's client page, Progress tab: "Avg / Week"
// was larger than "Total Logged".
//
// The span was `inDays / 7` with no floor: 3 workouts whose first was
// yesterday averaged 3 / (1/7) = 21.0 a week beside "Total Logged 3" — a
// figure a coach reads as a client training three times a day. A span
// shorter than a week now counts as one week, so the average is never more
// than the workouts logged; spans of a week or more are unchanged (controls).
//
// MOCKED: fake PostgREST, overridden providers.
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission17/before_copies/wk8/ (failfirst/m17_wk8_prefix.log; the
// unit group cannot compile on the old code — the function did not exist).

const _uid = '00000000-0000-4000-8000-0000000017f8';
const _client = 'client-wk8';

String _daysAgo(int d) => DateTime.now()
    .subtract(Duration(days: d, hours: 1))
    .toUtc()
    .toIso8601String();

void main() {
  group('workoutsPerWeek', () {
    final now = DateTime(2026, 12, 6, 12);
    test('3 workouts, the first yesterday: 3.0, not 21.0', () {
      expect(
          workoutsPerWeek(3, now.subtract(const Duration(days: 1)), now: now),
          3);
    });
    test('the first today: the total, not a division by zero', () {
      expect(workoutsPerWeek(2, now, now: now), 2);
    });
    test('control: 8 over 4 weeks is 2.0, as before', () {
      expect(
          workoutsPerWeek(8, now.subtract(const Duration(days: 28)), now: now),
          2);
    });
    test('control: 3 over exactly a week is 3.0', () {
      expect(
          workoutsPerWeek(3, now.subtract(const Duration(days: 7)), now: now),
          3);
    });
  });

  group('Progress tab', () {
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await initSignedInSupabase(RowCheckingPostgrest(_uid));
    });

    Future<void> open(WidgetTester t, List<int> daysAgo) async {
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 4000);
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          clientDetailProvider(_client).overrideWith((ref) async => {
                'id': _client,
                'first_name': 'Jordan',
                'last_name': 'Test',
                'role': 'client',
                // newest first, as the page reads them
                'workout_logs': [
                  for (final d in daysAgo) {'completed_at': _daysAgo(d)},
                ],
              }),
          clientScheduleProvider(_client).overrideWith((ref) async => null),
          clientScoreProvider(_client).overrideWith((ref) async => null),
        ],
        child: const MaterialApp(
            home: ClientDetailScreen(
                clientId: _client, clientName: 'Jordan', owner: _uid)),
      ));
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      await t.tap(find.text('Progress').first);
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      await t.ensureVisible(find.text('Avg / Week'));
      await t.pump();
    }

    /// The figure drawn with [label].
    String figure(WidgetTester t, String label) {
      final stat = find
          .ancestor(of: find.text(label), matching: find.byType(Column))
          .first;
      return t
          .widgetList<Text>(
              find.descendant(of: stat, matching: find.byType(Text)))
          .map((w) => w.data ?? '')
          .firstWhere((s) => s != label);
    }

    testWidgets('3 workouts since yesterday: Avg / Week is 3.0, not 21.0',
        (t) async {
      await open(t, [0, 0, 1]);
      expect(figure(t, 'Total Logged'), '3', reason: 'premise');
      expect(figure(t, 'Avg / Week'), '3.0',
          reason: 'THE defect: 21.0 a week beside Total Logged 3');
    });

    testWidgets('control: 8 workouts over four weeks is 2.0, as before',
        (t) async {
      await open(t, [0, 4, 8, 12, 16, 20, 24, 28]);
      expect(figure(t, 'Total Logged'), '8', reason: 'premise');
      expect(figure(t, 'Avg / Week'), '2.0');
    });
  });
}
