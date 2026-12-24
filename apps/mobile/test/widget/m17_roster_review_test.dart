import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · review of UX-9 / UX-10 (coach/messaging reviewer F5, F6) · the
// coach dashboard's Clients tab.
//
//  * F5 · UX-9 gave the Clients list its own ScrollController (to scroll it to
//    the roster). A list with its own controller is not the screen's primary
//    one, so on iOS a tap on the status bar no longer scrolled it to the top,
//    as it does on every other tab. "All N clients" now finds the list from
//    the roster header itself, and the list is primary again.
//  * F6 · the roster card's "Message" and "Progress" (made live by UX-10)
//    were bare tap areas about 32 dp tall with no button role. Each is now a
//    button named by its own words, at least 44 dp tall.
//
// Harness as m17_roster_links_test.dart. MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission17/before_copies/revcm/ (failfirst/m17_revcm_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017e3';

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

  group('F5 · the Clients list is the primary scroll view again', () {
    testWidgets('on iOS a tap on the status bar scrolls it to the top',
        (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await show(t);
      // A phone with a status bar (the Scaffold answers a tap there only
      // when its status-bar strip is on top).
      t.view.padding = const FakeViewPadding(top: 47);
      await pumpFor(t);
      final list = t.state<ScrollableState>(rosterList()).position;
      list.jumpTo(600);
      await pumpFor(t);
      expect(list.pixels, 600, reason: 'premise: scrolled down');
      // How iOS reports a tap on the status bar (WidgetsBinding's
      // handleScrollToTop), which the screen's Scaffold answers by scrolling
      // its primary scroll view to the top.
      await t.binding.defaultBinaryMessenger.handlePlatformMessage(
          SystemChannels.statusBar.name,
          SystemChannels.statusBar.codec
              .encodeMethodCall(const MethodCall('handleScrollToTop')),
          (_) {});
      await pumpFor(t, 12);
      expect(list.pixels, 0,
          reason: 'THE defect: the list had its own controller; the status '
              'bar tap did not reach it');
      debugDefaultTargetPlatformOverride = null;
      await unmount(t);
    });

    testWidgets('control: "All 12 clients" still shows the roster', (t) async {
      await show(t);
      await t.tap(find.text('All 12 clients'));
      await pumpFor(t, 8);
      expect(listOffset(t), greaterThan(0));
      expect(t.getRect(firstCard()).top, inInclusiveRange(0, 844 / 2));
      await unmount(t);
    });
  });

  group("F6 · a card's Message and Progress", () {
    for (final word in ['Message', 'Progress']) {
      testWidgets('"$word" is a named button, at least 44 dp tall', (t) async {
        final handle = t.ensureSemantics();
        await show(t);
        await t.scrollUntilVisible(firstCard(), 200, scrollable: rosterList());
        // The first card's own control (the triage rows above have others).
        final card = t.getRect(firstCard());
        final label =
            find.byWidgetPredicate((w) => w is Text && w.data == word);
        final mine = label
            .evaluate()
            .map((e) => find.byWidget(e.widget))
            .where((f) => t.getRect(f).top > card.top)
            .reduce((a, b) => t.getRect(a).top <= t.getRect(b).top ? a : b);
        await t.ensureVisible(mine);
        await pumpFor(t);
        final data = t.getSemantics(mine).getSemanticsData();
        expect(data.label, word, reason: 'named by its own words');
        expect(data.flagsCollection.isButton, isTrue,
            reason: 'THE defect: no button role');
        expect(data.hasAction(SemanticsAction.tap), isTrue,
            reason: 'THE defect: the tap was not on the named node');
        // Its tap area (the semantics rect is clipped to the viewport).
        final target = find
            .ancestor(of: mine, matching: find.byType(GestureDetector))
            .first;
        expect(t.getSize(target).height, greaterThanOrEqualTo(44),
            reason: 'THE defect: about 32 dp tall');
        handle.dispose();
        await unmount(t);
      });
    }
  });
}
