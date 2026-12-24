import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W3 · NUM-10 (REVIEW_I4_NUMERIC, coach-dashboard part): a
// workout's age on the coach's Workouts tab could be negative.
//
// `completed_at` is written from the MEMBER's device clock
// (workout_service.dart). A member whose clock runs a few minutes fast
// finishes a workout "in the future" as the coach's device sees it, and the
// tab printed "-3m ago" (and "-90m ago": a negative age is also "under an
// hour"). A negative age now reads as zero, "0m ago", the text a workout just
// finished already gets (as M23-MS-F3 did for a backwards clock).
//
// Harness: the real screen, its reads overridden with rows (as
// m17_coach_dashboard_fit_test). MOCKED. HOW TO SEE IT FAIL:
// coach_dashboard_screen.dart from cplus-run/mission25/impl/W3/before/
// (logs/NUM-10_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a10';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  final clients = <Map<String, dynamic>>[
    {'id': 'c1', 'first_name': 'Ana', 'last_name': 'Lee'},
  ];

  Map<String, dynamic> workout(String title, DateTime at) => {
        'id': title,
        'user_id': 'c1',
        'workout_title': title,
        'duration_minutes': 30,
        'completed_at': at.toUtc().toIso8601String(),
      };

  Future<void> showWorkouts(
      WidgetTester t, List<Map<String, dynamic>> workouts) async {
    t.view.physicalSize = const Size(1000, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider
            .overrideWith((ref) async => ownedBy(_uid, clients)),
        clientCheckinsProvider
            .overrideWith((ref) async => ownedBy(_uid, const [])),
        clientWorkoutLogsProvider
            .overrideWith((ref) async => ownedBy(_uid, workouts)),
        coachNotificationsProvider
            .overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider
            .overrideWith((ref) async => ownedBy(_uid, <ClientSignals>[])),
        coachAiSignalsProvider.overrideWith((ref) async => const []),
        sentInvitesProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: CoachDashboardScreen()),
    ));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    t.widget<TabBar>(find.byType(TabBar)).controller!.index = 3;
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets(
      'a workout completed "in the future" (the member\'s clock is fast) is '
      '0m ago, never negative', (t) async {
    final now = DateTime.now();
    await showWorkouts(t, [
      workout('Fast clock', now.add(const Duration(minutes: 3))),
      workout('Very fast clock', now.add(const Duration(minutes: 90))),
    ]);
    expect(find.text('Fast clock'), findsOneWidget,
        reason: 'premise: the Workouts tab with its rows');
    expect(find.text('Very fast clock'), findsOneWidget);
    expect(find.textContaining(RegExp(r'-\d+[mhd] ago')), findsNothing,
        reason: 'THE defect: a negative age, "-3m ago" / "-90m ago"');
    expect(find.text('0m ago'), findsNWidgets(2));
  });

  testWidgets('control: past workouts keep their age', (t) async {
    final now = DateTime.now();
    await showWorkouts(t, [
      workout('Just now', now),
      workout('Morning', now.subtract(const Duration(hours: 3, minutes: 5))),
      workout('Monday', now.subtract(const Duration(days: 2, hours: 1))),
    ]);
    expect(find.text('0m ago'), findsOneWidget);
    expect(find.text('3h ago'), findsOneWidget);
    expect(find.text('2d ago'), findsOneWidget);
  });
}
