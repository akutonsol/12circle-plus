import 'package:circle_fitness/features/goals/presentation/goals_screen.dart';
import 'package:circle_fitness/features/insights/presentation/insights_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-27 · Insights and Goals at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/hgfit/probe_prefix.log):
//  * Insights: the score ring is 128 dp and holds "TODAY", the score and the
//    trend — from 2x they no longer fit inside it; beside the ring, each of
//    the hero's stats ("Workouts this week" and its figure) and each of
//    Today's Breakdown's rows ("Workout" and "30 / 30") could not wrap; the
//    "PERFORMANCE" label could not either (3x).
//  * Goals: a goal's progress line ("95 / 120 kg" and "38%") could not wrap
//    (from 2x).
// Above 1.3x the ring's figures go under the ring and the stats under both
// (as Home's score and Nutrition's calories do, OD-M17-17 items 3 and 13);
// the label/figure pairs use SpreadWrap (UX-21): spread while they fit,
// wrapped when they do not. Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST with a week of
// daily scores, a check-in and two workouts (Insights) and one goal (Goals).
// MOCKED.
// HOW TO SEE IT FAIL: insights_screen.dart and goals_screen.dart from
// cplus-run/mission17/before_copies/ux27/ (failfirst/m17_ux27_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4552';
const _goal = 'Bench press one hundred and twenty kilograms';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    final now = DateTime.now();
    String day(int ago) =>
        now.subtract(Duration(days: ago)).toIso8601String().split('T')[0];
    server.reads['daily_scores'] = [
      for (var i = 6; i >= 0; i--)
        {
          'user_id': _uid,
          'score_date': day(i),
          'total_score': 60 + i * 3,
          'workout_points': 30,
          'nutrition_points': 18,
          'habits_points': 12,
          'checkin_points': 10,
          'community_points': 5,
        },
    ];
    server.reads['weekly_checkins'] = {
      'energy_level': 4,
      'sleep_hours_avg': 7.5,
      'stress_level': 3,
      'created_at': now.toUtc().toIso8601String(),
    };
    server.reads['workout_logs'] = [
      {'id': 'l1'},
      {'id': 'l2'},
    ];
    server.reads['goals'] = [
      {
        'id': 'g1',
        'client_id': _uid,
        'title': _goal,
        'type': 'performance',
        'start_value': 80,
        'target_value': 120,
        'current_value': 95,
        'unit': 'kg',
        'status': 'active',
        'created_at': '2026-11-01T10:00:00Z',
        'target_date': '2027-03-01',
      },
    ];
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    await t.pumpWidget(ProviderScope(child: MaterialApp(home: screen)));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Insights': (() => const InsightsScreen(), 'Workouts this week'),
    'Goals': (() => const GoalsScreen(), _goal),
  };

  for (final MapEntry(key: name, value: (screen, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(MaterialApp), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(MaterialApp));
            await close(t);
          });
        }
      }
    });
  }

  /// [value] is on [label]'s line, well to its right.
  void spread(WidgetTester t, String label, String value) {
    final l = t.getRect(find.text(label));
    final v = t.getRect(find.text(value));
    expect(v.center.dy, closeTo(l.center.dy, 1), reason: '$value: one line');
    expect(v.left, greaterThan(l.right + 40), reason: '$value: at the right');
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets(
        'control at ${s}x (860 dp): Insights\' figures inside the ring, the '
        'stats beside it, each figure on its label\'s line', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const InsightsScreen());
      final score = t.getRect(find.text('60'));
      final today = t.getRect(find.text('TODAY'));
      final title = t.getRect(find.text('12 Circle Score'));
      // The ring is 128 dp: its figures sit inside it, left of the stats.
      expect(today.top, greaterThan(score.top - 64));
      expect(score.right, lessThan(title.left));
      expect(title.top, lessThan(score.bottom),
          reason: 'the stats are beside the ring, not under it');
      spread(t, 'Workouts this week', '2');
      spread(t, 'Workout', '30 / 30');
      await close(t);
    });
  }

  for (final s in [2.0, 3.0]) {
    testWidgets(
        'at ${s}x on 320 dp: Insights\' figures are shown whole, under the '
        'ring, and the stats under them', (t) async {
      fitWindow(t, 320, 568 * 4, s);
      await open(t, const InsightsScreen());
      for (final text in ['TODAY', '60', '▼ 13%']) {
        expect(find.text(text), findsOneWidget, reason: text);
        expectWholeOnOneLine(t, find.text(text));
      }
      final today = t.getRect(find.text('TODAY'));
      final title = t.getRect(find.text('12 Circle Score'));
      final ring = t.getRect(find
          .ancestor(of: find.byType(CustomPaint), matching: find.byType(Stack))
          .first);
      expect(ring.size, const Size(128, 128), reason: 'premise: the ring');
      expect(today.top, greaterThanOrEqualTo(ring.bottom),
          reason: 'the figures are under the ring');
      expect(title.top, greaterThan(t.getRect(find.text('60')).bottom),
          reason: 'the stats are under the figures');
      await close(t);
    });
  }

  testWidgets(
      'control at 1x (860 dp): a goal\'s figures and its percentage on one '
      'line, as before', (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    await open(t, const GoalsScreen());
    spread(t, '95 / 120 kg', '38%');
    await close(t);
  });
}
