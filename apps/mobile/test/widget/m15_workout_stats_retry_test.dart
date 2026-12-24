import 'dart:async';

import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/coach_client_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// M15 · the coach's "Client Workout Stats" screen had no way back from a failed
// load. Its error arm drew "Error loading stats" and nothing else: the coach —
// sent here by "Needs you today" for an at-risk client — had to leave the
// screen and come back to read it again. It now carries the app's shared
// failure card, whose Try again reads the stats again.

const _coach = 'coach-1';

void main() {
  late int reads;
  late List<Completer<List<Map<String, dynamic>>>> answers;

  setUp(() {
    reads = 0;
    answers = [];
  });

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        restoringUserIdProvider.overrideWithValue(_coach),
        clientWorkoutStatsProvider(_coach).overrideWith((ref) {
          reads++;
          final c = Completer<List<Map<String, dynamic>>>();
          answers.add(c);
          return c.future;
        }),
      ],
      child: const MaterialApp(home: CoachClientWorkoutScreen()),
    ));
    await t.pump();
  }

  Future<void> fail(WidgetTester t) async {
    answers.last.completeError(StateError('stats read failed'));
    await t.pump();
    await t.pump();
  }

  testWidgets('a failed load offers Try again, and Try again reads the stats again',
      (t) async {
    await open(t);
    await fail(t);
    expect(find.text('Error loading stats'), findsOneWidget);
    expect(find.byType(SectionLoadFailure), findsOneWidget,
        reason: 'THE defect: a failed load had no retry');
    final tryAgain = find.text('Try again');
    expect(tryAgain, findsOneWidget);
    expect(reads, 1);

    await t.tap(tryAgain);
    await t.pump();
    expect(reads, 2, reason: 'Try again reads the stats again');
    // While the re-read is out the card stays up, busy: no second tap.
    expect(find.byType(SectionLoadFailure), findsOneWidget);
    expect(find.text('Try again'), findsNothing);

    answers.last.complete([
      {
        'client_id': 'client-1',
        'client_name': 'Jordan Test',
        'total_completed': 3,
        'workouts_this_week': 1,
        'completion_rate_pct': 80,
        'last_workout_at': null,
      },
    ]);
    await t.pump();
    await t.pump();
    expect(find.text('Jordan Test'), findsOneWidget);
    expect(find.byType(SectionLoadFailure), findsNothing);
  });

  testWidgets('a retry that fails again keeps the card and its Try again', (t) async {
    await open(t);
    await fail(t);
    await t.tap(find.text('Try again'));
    await t.pump();
    await fail(t);
    expect(reads, 2);
    expect(find.byType(SectionLoadFailure), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('the Try again control is named for a screen reader', (t) async {
    final semantics = t.ensureSemantics();
    await open(t);
    await fail(t);
    expect(find.bySemanticsLabel(RegExp(r'^Try again: load ')), findsOneWidget);
    semantics.dispose();
  });
}
