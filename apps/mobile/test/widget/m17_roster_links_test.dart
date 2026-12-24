import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · the coach dashboard's Clients tab.
//
//  * UX-9 · "All N clients" (FIT-032's roster link, on Needs you today) went
//    to `/coach-dashboard` — the screen it is drawn on — so nothing happened.
//    The roster is this tab's own list, under the triage and Client
//    Intelligence header (the Coach Tools "Clients" tile also lands here); the
//    link now scrolls the list to it. The dedicated roster screen the design
//    commission lists (N-K03) does not exist and is not invented here.
//  * UX-10 · a client card's "Progress" button had no handler: a tap fell
//    through to the card and opened the client on Overview. It opens the
//    client on Progress; the rest of the card still opens Overview (control).
//
// Harness as m17_named_avatar_controls_test.dart (UX-7). MOCKED.
// HOW TO SEE IT FAIL: the three files in cplus-run/mission17/before_copies/ux910/
// (failfirst/m17_ux910_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017a9';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> pumpFor(WidgetTester t, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester t) async {
    fitWindow(t, 390, 844, 1.0);
    final router = GoRouter(initialLocation: '/coach-dashboard', routes: [
      GoRoute(
          path: '/coach-dashboard',
          builder: (_, __) => const CoachDashboardScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider.overrideWith((ref) async => ownedBy(_uid, [
              for (var i = 0; i < 12; i++)
                <String, dynamic>{
                  'id': 'client-$i',
                  'first_name': 'Client',
                  'last_name': 'No$i',
                },
            ])),
        clientCheckinsProvider.overrideWith(
            (ref) async => ownedBy(_uid, <Map<String, dynamic>>[])),
        clientWorkoutLogsProvider.overrideWith(
            (ref) async => ownedBy(_uid, <Map<String, dynamic>>[])),
        coachNotificationsProvider
            .overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider.overrideWith((ref) async => ownedBy(_uid, [
              for (var i = 0; i < 4; i++)
                ClientSignals(
                    clientId: 'client-$i',
                    clientName: 'Triage $i',
                    unrepliedCheckinWeek: 14),
            ])),
        coachAiSignalsProvider.overrideWith((ref) async => const []),
        sentInvitesProvider.overrideWith((ref) async => const []),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await pumpFor(t);
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await pumpFor(t);
  }

  /// The roster's first card (the triage rows have other names).
  Finder firstCard() => find.text('Client No0');

  /// The Clients tab's list.
  Finder rosterList() => find
      .ancestor(
          of: find.text('CLIENT INTELLIGENCE'),
          matching: find.byType(Scrollable))
      .first;

  double listOffset(WidgetTester t) =>
      t.state<ScrollableState>(rosterList()).position.pixels;

  group('UX-9 · All N clients', () {
    testWidgets('shows the roster: the list scrolls to the first client',
        (t) async {
      await show(t);
      expect(find.text('All 12 clients'), findsOneWidget, reason: 'premise');
      expect(firstCard().evaluate().isEmpty || t.getRect(firstCard()).top > 844,
          isTrue,
          reason: 'premise: the roster starts below the fold');
      expect(listOffset(t), 0, reason: 'premise');
      await t.tap(find.text('All 12 clients'));
      await pumpFor(t, 8);
      expect(find.byType(CoachDashboardScreen), findsOneWidget);
      expect(listOffset(t), greaterThan(0),
          reason: 'THE defect: it went to this screen; nothing moved');
      final card = t.getRect(firstCard());
      expect(card.top, inInclusiveRange(0, 844 / 2),
          reason: 'the first client is on screen, near the top');
      await unmount(t);
    });

    testWidgets('a screen reader\'s press does the same', (t) async {
      final handle = t.ensureSemantics();
      await show(t);
      final node = t.getSemantics(find.bySemanticsLabel('All 12 clients'));
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await pumpFor(t, 8);
      expect(listOffset(t), greaterThan(0), reason: 'THE defect');
      handle.dispose();
      await unmount(t);
    });
  });

  group('UX-10 · a client card', () {
    int openedOn(WidgetTester t) {
      final page = find.byType(ClientDetailScreen);
      expect(page, findsOneWidget, reason: 'the client was opened');
      return t
          .widget<TabBar>(
              find.descendant(of: page, matching: find.byType(TabBar)))
          .controller!
          .index;
    }

    testWidgets('"Progress" opens the client on Progress', (t) async {
      await show(t);
      await t.scrollUntilVisible(firstCard(), 200, scrollable: rosterList());
      final progress = find.text('Progress').first;
      await t.ensureVisible(progress);
      await pumpFor(t);
      await t.tap(progress);
      await pumpFor(t, 10);
      expect(openedOn(t), 3,
          reason: 'THE defect: no handler; the card opened Overview (0)');
      await unmount(t);
    });

    testWidgets('control: the card itself opens Overview', (t) async {
      await show(t);
      await t.scrollUntilVisible(firstCard(), 200, scrollable: rosterList());
      await pumpFor(t);
      await t.tap(firstCard());
      await pumpFor(t, 10);
      expect(openedOn(t), 0);
      await unmount(t);
    });
  });
}
