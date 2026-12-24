import 'dart:async';

import 'package:circle_fitness/core/notifications/notification_watcher.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 15 · check-ins (round 2, finding 3): "Needs you today" (FIT-032) was
// re-read only on a new visit to the dashboard. A client's new check-in
// notified the coach and updated the "Checked In" stat and the client card, but
// not the triage card; pulling the Clients list down re-read everything on it
// except that card; and once its read failed, "Couldn't load what needs you
// today" stayed until the coach left the screen.

const _client = {'id': 'c1', 'first_name': 'Ana', 'last_name': 'Lee'};

void main() {
  test("a client's new check-in re-reads what needs the coach today", () {
    final seen = <ProviderOrFamily>[];
    refreshForNotification('weekly_checkins', seen.add);
    expect(seen, contains(coachSubmittedCheckinsProvider),
        reason: 'premise: the review queue');
    expect(seen, contains(coachTriageSignalsProvider),
        reason: 'THE defect: the triage card kept its old answer');
  });

  testWidgets('pulling the Clients list down retries a failed triage read',
      (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 1800);
    addTearDown(tester.view.reset);
    var reads = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coachClientsProvider.overrideWith((ref) async => const [_client]),
        clientCheckinsProvider.overrideWith((ref) async => const []),
        clientWorkoutLogsProvider.overrideWith((ref) async => const []),
        coachNotificationsProvider.overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider.overrideWith((ref) async {
          reads++;
          if (reads == 1) throw Exception('offline');
          return const <ClientSignals>[];
        }),
      ],
      child: const MaterialApp(home: CoachDashboardScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text("Couldn't load what needs you today"), findsOneWidget,
        reason: 'premise: the first read failed');
    final before = reads;

    // The pull itself: the refresh of the indicator that holds the client list.
    final pull = tester
        .widget<RefreshIndicator>(find
            .ancestor(of: find.text('Ana Lee').first,
                matching: find.byType(RefreshIndicator))
            .first)
        .onRefresh;
    unawaited(pull());
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(reads, greaterThan(before),
        reason: 'THE defect: pull-to-refresh did not re-read the triage card');
    expect(find.text("Couldn't load what needs you today"), findsNothing);
  });
}
