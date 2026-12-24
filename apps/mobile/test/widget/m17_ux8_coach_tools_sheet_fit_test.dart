// RESTORED in Mission 18 (finding X-1 of the M18 reconciliation): this file
// was test/widget/m17_coach_tools_fit_test.dart when UX-8 wrote it. UX-37
// later wrote a different file under the same name, so these UX-8 tests
// were lost. Recovered verbatim (below this note) from
// mission17/review/area_coach_messaging.diff and m17_interim.diff, which agree.
// Evidence: cplus-run/mission18/x1/.

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-8 · the coach dashboard's Coach Tools sheet.
//
// Its 14 tools were a 3-column grid of fixed-shape tiles (aspect 0.95): from
// 1.3× text a label ("Availability", "Exercises") no longer fitted its tile
// and the tiles overflowed. And each tile was a bare GestureDetector: a
// screen reader heard "Availability" — not that it was a button.
// Now each tile is a button named by its label, and from 1.3× the tools are a
// list of full-width rows (icon, then the label), which fits at any phone
// width. The grid is kept while every label fits its tile whole on one line
// (at 1× on a phone in its own font; control at 600 dp in the test font).
//
// Harness as m17_named_avatar_controls_test.dart (UX-7). MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission17/before_copies/ux8/ (failfirst/m17_ux8_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017a8';

const _tools = [
  'Availability',
  'Business',
  'Compliance',
  'Copilot',
  'Program AI',
  'Adapt',
  'Reviews',
  'Programs',
  'Exercises',
  'My Plan',
  'Packages',
  'Payments',
  'Classes',
  'Refresh',
];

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

  /// The dashboard with Coach Tools open, at [w]×[h] dp and [scale]× text.
  Future<void> openTools(WidgetTester t, num w, double h, double scale) async {
    fitWindow(t, w, h, scale);
    final router = GoRouter(initialLocation: '/coach-dashboard', routes: [
      GoRoute(
          path: '/coach-dashboard',
          builder: (_, __) => const CoachDashboardScreen()),
      GoRoute(
          path: '/compliance',
          builder: (_, __) => const Scaffold(body: Text('AT /compliance'))),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider.overrideWith((ref) async => const []),
        clientCheckinsProvider.overrideWith((ref) async => const []),
        clientWorkoutLogsProvider.overrideWith((ref) async => const []),
        coachNotificationsProvider
            .overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider.overrideWith((ref) async => const []),
        coachAiSignalsProvider.overrideWith((ref) async => const []),
        sentInvitesProvider.overrideWith((ref) async => const []),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await pumpFor(t);
    await t.tap(find.byIcon(Icons.grid_view_rounded));
    await pumpFor(t);
    expect(find.text('Coach Tools'), findsOneWidget, reason: 'premise: open');
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await pumpFor(t);
  }

  Finder sheet() => find.byType(BottomSheet);

  testWidgets('each tool is a button named by its label', (t) async {
    final h = t.ensureSemantics();
    await openTools(t, 390, 844, 1.0);
    for (final tool in _tools) {
      // The whole button, mid-sheet: a node the sheet's edge cuts is smaller.
      Scrollable.ensureVisible(
          t.element(find
              .ancestor(
                  of: find.text(tool), matching: find.byType(GestureDetector))
              .first),
          alignment: 0.5);
      await t.pump();
      expectNamedButton(t, tool); // THE defect: no button role
    }
    h.dispose();
    await unmount(t);
  });

  group('fits', () {
    for (final MapEntry(key: w, value: h) in fitPhones.entries) {
      for (final s in fitScales) {
        testWidgets(
            '$w dp at ${s}x: no overflow, text not shrunk, every tool '
            'reachable', (t) async {
          final seen = recordOverflows();
          await openTools(t, w, h, s);
          for (final tool in _tools) {
            await t.ensureVisible(find.text(tool));
            await t.pump();
            final r = t.getRect(find.text(tool));
            expect(r.top >= 0 && r.bottom <= h, isTrue,
                reason: '"$tool" can be brought on screen');
          }
          expect(overflowsIn(t, seen, sheet()), isEmpty,
              reason: 'THE defect: the tiles overflowed');
          expectTextNotShrunk(t, sheet(), s);
          await unmount(t);
        });
      }
    }
  });

  // The grid is kept while every label fits its tile on one line. In the test
  // font (about twice a phone font's width) that needs a wide window; on a
  // phone in its own font at 1x it is the grid, as before. Measured, not
  // assumed (`_lineWidth`).
  testWidgets('control: at 1x, labels fitting, the tools are a 3-column grid',
      (t) async {
    await openTools(t, 600, 1000, 1.0);
    final a = t.getRect(find.text('Availability'));
    final b = t.getRect(find.text('Business'));
    final c = t.getRect(find.text('Compliance'));
    expect(
        (a.center.dy - b.center.dy).abs() < 1 &&
            (b.center.dy - c.center.dy).abs() < 1,
        isTrue,
        reason: 'three in a row');
    expect(a.center.dx < b.center.dx && b.center.dx < c.center.dx, isTrue);
    await unmount(t);
  });

  testWidgets('control: a tap opens the tool and closes the sheet', (t) async {
    await openTools(t, 390, 844, 1.0);
    await t.tap(find.text('Compliance'));
    await pumpFor(t);
    expect(find.text('AT /compliance'), findsOneWidget);
    await unmount(t);
  });

  testWidgets('a screen reader\'s press opens the tool', (t) async {
    final h = t.ensureSemantics();
    await openTools(t, 390, 844, 1.0);
    final node = t.getSemantics(find.bySemanticsLabel('Compliance'));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await pumpFor(t);
    expect(find.text('AT /compliance'), findsOneWidget);
    h.dispose();
    await unmount(t);
  });
}
