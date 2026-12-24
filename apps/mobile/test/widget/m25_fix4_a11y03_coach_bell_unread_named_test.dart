import 'package:circle_fitness/core/widgets/app_top_nav.dart' show unreadDetail;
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

// Mission 25 · FIX4 · M25-A11Y-03 (item4 REVIEW_ITEM4_A11Y): the coach's
// unread count was visual only. The bell's name was always "Notifications",
// so a screen-reader coach was never told anything was unread, while the
// badge (PS-I4-08's count, EA-I4-15's box) drew it.
//
// Now, while the badge draws a count, the bell is named with the member's
// bell's existing words through the same helper (`unreadDetail`,
// core/widgets/app_top_nav.dart; app_scaffold.dart says "Notifications, 3
// unread"): "Notifications, 12 unread". No badge (no unread, or not read
// yet): "Notifications", as before (coach_notifications_sheet_failure_test
// and m25_w3_ea15 pin that). The "couldn't check" name is unchanged.
//
// Harness: m25_w3_ea15_coach_badge_large_text_test's. MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/A11Y-03_before.log).

const _uid = '00000000-0000-4000-8000-0000000f4a03';

Map<String, dynamic> _row(int i, {required bool read}) => {
      'id': 'n-$i',
      'recipient_id': _uid,
      'type': 'new_client',
      'title': 'New client $i',
      'body': '',
      'read': read,
      'created_at': '2026-12-01T10:00:00Z',
    };

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> show(WidgetTester t, {required int unread, int read = 0}) async {
    t.view.physicalSize = const Size(1000, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider.overrideWith((ref) async => const []),
        clientCheckinsProvider.overrideWith((ref) async => const []),
        clientWorkoutLogsProvider.overrideWith((ref) async => const []),
        coachNotificationsProvider
            .overrideWith((ref) => Stream.value(ownedBy(_uid, [
                  for (var i = 0; i < unread; i++) _row(i, read: false),
                  for (var i = 0; i < read; i++) _row(100 + i, read: true),
                ]))),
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
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets(
      'THE defect: 12 unread — the badge draws "9+" and the bell is named '
      '"Notifications, 12 unread" (the member bell\'s words)', (t) async {
    final handle = t.ensureSemantics();
    await show(t, unread: 12);
    expect(find.text('9+'), findsOneWidget, reason: 'premise: the badge');
    expect(unreadDetail(12), '12 unread',
        reason: "premise: the member bell's helper");
    expect(find.bySemanticsLabel('Notifications, 12 unread'), findsOneWidget,
        reason: 'THE defect: the count was visual only');
    expect(find.bySemanticsLabel('Notifications'), findsNothing);
    handle.dispose();
  });

  testWidgets('one unread: "Notifications, 1 unread"', (t) async {
    final handle = t.ensureSemantics();
    await show(t, unread: 1, read: 3);
    expect(find.text('1'), findsOneWidget, reason: 'premise: the badge');
    expect(find.bySemanticsLabel('Notifications, 1 unread'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('control: nothing unread (no badge) — "Notifications", as before',
      (t) async {
    final handle = t.ensureSemantics();
    await show(t, unread: 0, read: 2);
    expect(find.bySemanticsLabel('Notifications'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('unread')), findsNothing);
    handle.dispose();
  });
}
