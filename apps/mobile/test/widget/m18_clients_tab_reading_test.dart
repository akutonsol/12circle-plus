// Mission 18 · CW-5: the coach's Clients tab said every client had missed
// their check-in while the check-ins were still being read.
//
// The tab was given the check-ins as `checkins.valueOrNull ?? []` and only the
// roster's `reading` flag. Over that empty stand-in it counted "Missed CI" as
// every client, wrote the AI recommendation "N clients have not submitted a
// check-in — send a follow-up message.", and drew "No check-in" on every row,
// until the read landed. The same screen's rule (D4): "Until each list
// arrives, its tab and its count say so instead of 'none'"; the summary
// strip already shows '—' for the same counts. The workouts read in flight
// made the same tab say "No client workouts logged this week".
//
// Harness: coach_tabs_failed_read_test.dart's, copied unchanged.
//
// HOW TO SEE IT FAIL: run against cb3b883's coach_dashboard_screen.dart:
// "No check-in" is on the row, Missed CI reads 1 and the recommendation is
// shown while the check-ins read is pending.
import 'dart:async';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Every read the screen makes is overridden, so no request leaves the test.

typedef _Rows = List<Map<String, dynamic>>;

const _client = {'id': 'c1', 'first_name': 'Ana', 'last_name': 'Lee'};

Widget _dashboard({
  required FutureOr<_Rows> Function() clients,
  required FutureOr<_Rows> Function() checkins,
  required FutureOr<_Rows> Function() workouts,
}) =>
    ProviderScope(
      overrides: [
        coachClientsProvider.overrideWith((ref) async => clients()),
        clientCheckinsProvider.overrideWith((ref) async => checkins()),
        clientWorkoutLogsProvider.overrideWith((ref) async => workouts()),
        coachNotificationsProvider
            .overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: CoachDashboardScreen()),
    );

Future<void> _settle(WidgetTester tester) async {
  // The screen re-reads every list after its first frame; let that settle.
  for (var i = 0; i < 4; i++) {
    await tester.pump();
  }
}

/// Tall enough that the roster rows below Client Intelligence are built.
void _tall(WidgetTester tester) {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(900, 4000);
  addTearDown(tester.view.reset);
}

/// The value drawn above [label] in the Client Intelligence chips.
String _chip(WidgetTester tester, String label) {
  final column =
      find.ancestor(of: find.text(label), matching: find.byType(Column)).first;
  final texts = tester
      .widgetList<Text>(
          find.descendant(of: column, matching: find.byType(Text)))
      .map((t) => t.data)
      .toList();
  return texts.first!;
}

void main() {
  _Rows empty() => const [];
  _Rows roster() => const [_client];

  testWidgets('check-ins still being read: nobody is said to have missed one',
      (tester) async {
    _tall(tester);
    final never = Completer<_Rows>();
    await tester.pumpWidget(_dashboard(
        clients: roster, checkins: () => never.future, workouts: empty));
    await _settle(tester);

    expect(find.text('Ana Lee'), findsOneWidget, reason: 'the roster arrived');
    expect(find.text('No check-in'), findsNothing,
        reason: 'THE defect: an unread list was drawn as "no check-in"');
    expect(_chip(tester, 'Missed CI'), '—');
    expect(find.textContaining('have not submitted a check-in'), findsNothing);
    expect(find.textContaining('has not submitted a check-in'), findsNothing);
  });

  testWidgets('control: once the check-ins answer, a missed one is counted',
      (tester) async {
    _tall(tester);
    await tester.pumpWidget(
        _dashboard(clients: roster, checkins: empty, workouts: empty));
    await _settle(tester);

    expect(find.text('No check-in'), findsOneWidget);
    expect(_chip(tester, 'Missed CI'), '1');
    expect(find.textContaining('not submitted a check-in'), findsOneWidget);
  });

  testWidgets('workouts still being read: no "no workouts logged" advice',
      (tester) async {
    _tall(tester);
    final never = Completer<_Rows>();
    await tester.pumpWidget(_dashboard(
        clients: roster, checkins: empty, workouts: () => never.future));
    await _settle(tester);

    expect(find.textContaining('No client workouts logged this week'),
        findsNothing);
  });

  test('the recommendations leave out what is not known', () {
    const clients = [_client];
    expect(
        generateCoachRecs(clients, const [], const []),
        containsAll([
          contains('not submitted a check-in'),
          contains('No client workouts logged this week'),
        ]));
    final recs = generateCoachRecs(clients, const [], const [],
        checkinsKnown: false, workoutsKnown: false);
    expect(recs.where((r) => r.contains('check-in')), isEmpty);
    expect(recs.where((r) => r.contains('workouts logged')), isEmpty);
  });
}
