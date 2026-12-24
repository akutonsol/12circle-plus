import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/coach_client_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 17 · WK-6, WK-9 · the coach's Client Workout Stats.
//
// WK-6 · completion_rate_pct is NULL for a client with no sessions at all
// (coach_client_workout_stats divides by NULLIF(count, 0)). The card read
// NULL as 0 and drew a red "0%" — to a coach, a client who quit everything —
// beside "No workouts yet". No sessions is not 0%: it now reads "—", in the
// muted colour; a real 0% (every session quit) is still a red "0%".
//
// WK-9 · the card at 320–430 dp and text 1.0–3.0 (fit matrix, P0-FL-58),
// collapsed and expanded: the chips wrap, and the rate, a PR's load and a
// session's minutes and status go under their text past 1.3×. And the list
// gets the screen: held fixed, the header grew to 476 of a 320×568 phone's
// 568 px at 3× and left the clients a 92 px window
// (wk69/probe_header_3x.dart.txt). Past 1.3× it now scrolls away with the
// list; at normal sizes it stays put (the control).
//
// MOCKED: overridden providers.
// HOW TO SEE IT FAIL: coach_client_workout_screen.dart from
// cplus-run/mission17/before_copies/wk69/ (failfirst/m17_wk69_prefix.log).

const _coach = 'coach-1';

Map<String, dynamic> _client(String id, String name, num? rate,
        {int done = 12, int active = 1, int week = 3, int quit = 2}) =>
    {
      'client_id': id,
      'client_name': name,
      'total_completed': done,
      'total_in_progress': active,
      'total_abandoned': quit,
      'workouts_this_week': week,
      'completion_rate_pct': rate,
      'last_workout_at': rate == null ? null : '2026-12-05T10:00:00Z',
    };

Future<void> _open(WidgetTester t, List<Map<String, dynamic>> clients) async {
  await t.pumpWidget(ProviderScope(
    overrides: [
      restoringUserIdProvider.overrideWithValue(_coach),
      clientWorkoutStatsProvider(_coach).overrideWith((ref) async => clients),
      clientPersonalRecordsProvider.overrideWith((ref, id) async => [
            {
              'exercise_name': 'Barbell Back Squat',
              'weight_kg': 142.5,
              'reps': 5
            },
          ]),
      clientRecentSessionsProvider.overrideWith((ref, id) async => [
            {
              'workout_title': 'Upper Body Strength and Conditioning',
              'status': 'completed',
              'duration_seconds': 3600,
              'completed_at': '2026-12-05T10:00:00Z',
            },
          ]),
    ],
    child: const MaterialApp(home: CoachClientWorkoutScreen()),
  ));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Text _badge(WidgetTester t, String text) => t.widget<Text>(find.text(text));

void main() {
  group('WK-6 · no sessions is not 0%', () {
    testWidgets('a client with no sessions reads "—", not a red 0%', (t) async {
      fitWindow(t, 390, 844, 1.0);
      await _open(t, [
        _client('c1', 'New Client', null, done: 0, active: 0, week: 0, quit: 0)
      ]);
      expect(find.text('No workouts yet'), findsOneWidget, reason: 'premise');
      expect(find.text('0%'), findsNothing,
          reason: 'THE defect: no sessions was drawn as a red 0%');
      expect(find.text('—'), findsOneWidget);
      expect(_badge(t, '—').style!.color, isNot(const Color(0xFFFFB4AB)),
          reason: 'not the alarm colour');
    });

    testWidgets('control: a real 0% (every session quit) is still a red 0%',
        (t) async {
      fitWindow(t, 390, 844, 1.0);
      await _open(
          t, [_client('c1', 'Quit Client', 0, done: 0, active: 0, quit: 3)]);
      expect(find.text('0%'), findsOneWidget);
      expect(_badge(t, '0%').style!.color, const Color(0xFFFFB4AB));
    });

    testWidgets('control: 80% reads 80%, in the good colour', (t) async {
      fitWindow(t, 390, 844, 1.0);
      await _open(t, [_client('c1', 'Good Client', 80)]);
      expect(find.text('80%'), findsOneWidget);
      expect(_badge(t, '80%').style!.color, const Color(0xFF6FFBBE));
    });
  });

  group('WK-9 · fit', () {
    for (final w in fitPhones.keys) {
      for (final s in fitScales) {
        for (final expanded in [false, true]) {
          testWidgets(
              '$w dp at ${s}x${expanded ? ', expanded' : ''}: no '
              'overflow, text not shrunk', (t) async {
            fitWindow(t, w, fitPhones[w]!, s);
            final seen = recordOverflows();
            await _open(t, [
              _client('c1', 'Bartholomew Alexandros', 100,
                  done: 128, active: 12, week: 14, quit: 27),
            ]);
            if (expanded) {
              // At 3× on a short phone the card starts below the fold.
              await t.ensureVisible(find.text('Bartholomew Alexandros'));
              await t.pump();
              await t.tap(find.text('Bartholomew Alexandros'));
              for (var i = 0; i < 4; i++) {
                await t.pump(const Duration(milliseconds: 50));
              }
              expect(find.text('TOP PERSONAL RECORDS'), findsOneWidget,
                  reason: 'premise: expanded');
            }
            expect(overflowsIn(t, seen, find.byType(CoachClientWorkoutScreen)),
                isEmpty,
                reason: 'THE defect: the card overflowed');
            expectTextNotShrunk(t, find.byType(CoachClientWorkoutScreen), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(CoachClientWorkoutScreen));
          });
        }
      }
    }
  });

  group('WK-9 · the list gets the screen', () {
    ScrollPosition position(WidgetTester t) =>
        t.state<ScrollableState>(find.byType(Scrollable).first).position;

    testWidgets(
        '320×568 at 3×: the header scrolls away; the list is not a '
        '92 px window', (t) async {
      fitWindow(t, 320, 568, 3.0);
      await _open(t, [_client('c1', 'Bartholomew Alexandros', 100)]);
      expect(position(t).viewportDimension, greaterThan(400),
          reason: 'THE defect: a fixed header left the list 92 of 568 px');
      final title = find.text('Client Workout Stats');
      final before = t.getRect(title).top;
      position(t).jumpTo(300);
      await t.pump();
      expect(t.getRect(title).top, lessThan(before),
          reason: 'the header scrolled with the list');
    });

    testWidgets('3×: a failed load still says so and offers Try again',
        (t) async {
      fitWindow(t, 320, 568, 3.0);
      final seen = recordOverflows();
      await t.pumpWidget(ProviderScope(
        overrides: [
          restoringUserIdProvider.overrideWithValue(_coach),
          clientWorkoutStatsProvider(_coach)
              .overrideWith((ref) async => throw StateError('offline')),
        ],
        child: const MaterialApp(home: CoachClientWorkoutScreen()),
      ));
      await t.pump();
      await t.pump();
      expect(find.byType(SectionLoadFailure), findsOneWidget);
      await t.ensureVisible(find.text('Try again'));
      expect(find.text('Try again'), findsOneWidget);
      expect(
          overflowsIn(t, seen, find.byType(CoachClientWorkoutScreen)), isEmpty);
    });

    testWidgets('3×: no clients still reads "No Active Clients"', (t) async {
      fitWindow(t, 320, 568, 3.0);
      final seen = recordOverflows();
      await _open(t, const []);
      await t.ensureVisible(find.text('No Active Clients'));
      expect(find.text('No Active Clients'), findsOneWidget);
      expect(
          overflowsIn(t, seen, find.byType(CoachClientWorkoutScreen)), isEmpty);
    });

    testWidgets('control: at 1× the header stays put while the list scrolls',
        (t) async {
      fitWindow(t, 390, 844, 1.0);
      await _open(t, [
        for (var i = 0; i < 12; i++) _client('c$i', 'Client $i', 80),
      ]);
      final title = find.text('Client Workout Stats');
      final before = t.getRect(title).top;
      position(t).jumpTo(300);
      await t.pump();
      expect(t.getRect(title).top, before);
    });
  });
}
