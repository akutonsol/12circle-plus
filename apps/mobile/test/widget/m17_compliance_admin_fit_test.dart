import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:circle_fitness/features/compliance/data/compliance_service.dart';
import 'package:circle_fitness/features/compliance/domain/compliance_provider.dart';
import 'package:circle_fitness/features/compliance/presentation/compliance_dashboard_screen.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-35 · the coach's Compliance board and the Admin Console's
// figures at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/b3fit/probe_prefix.log and
// probe_compliance.log; the other admin screens show "Not available to your
// role" to a member and fit, the vendor portal's empty state fits):
//  * Compliance: a client's signals ("Workouts/wk  4", "Check-in  3d ago") —
//    an icon, a label and a value in a Row that could not shrink
//    (compliance_dashboard_screen.dart:243) — from 1.3x on 320 dp, 2x
//    everywhere.
//  * Admin Console: twelve platform figures in a fixed 1.55:1 grid
//    (admin_dashboard_screen.dart:389) — a figure and its label overflowed
//    their tile from 1x on 320–390 dp in the test font.
// A signal's label and value wrap; the figures sit in rows as before, each
// row at least the tile's old height and as tall as its tallest tile when the
// text needs more. Nothing is shrunk.
//
// Harness: a signed-in account over the row-checking PostgREST; the roster
// (two clients, read for this account) and the platform figures overridden.
// MOCKED.
// HOW TO SEE IT FAIL: both files from cplus-run/mission17/before_copies/ux35/
// (failfirst/m17_ux35_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4559';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  final overrides = [
    complianceRosterProvider.overrideWith((ref) => ownedRead(
        _uid,
        () async => [
              ComplianceSummary(
                  clientId: 'c1',
                  name: 'Maximiliana Featherstonehaugh-Okonkwo',
                  avgScore: 82.5,
                  workoutsThisWeek: 4,
                  daysSinceCheckin: 3,
                  actionCompletion: 0.75,
                  goalsOnTrack: 2,
                  goalsTotal: 3),
              ComplianceSummary(
                  clientId: 'c2',
                  name: 'Jo Park',
                  avgScore: 31,
                  workoutsThisWeek: 0,
                  daysSinceCheckin: null,
                  actionCompletion: null,
                  goalsOnTrack: 0,
                  goalsTotal: 0),
            ])),
    platformStatsProvider.overrideWith((ref) async => {
          'total_users': 128456,
          'coaches': 1204,
          'clients': 98012,
          'new_signups_week': 3456,
          'active_relationships': 45678,
          'programs_created': 7890,
          'active_assignments': 34567,
          'workouts_logged': 9876543,
          'checkins_week': 23456,
          'total_challenges': 345,
          'total_events': 678,
          'vendors': 90,
        }),
    recentUsersProvider.overrideWith((ref) async => <Map<String, dynamic>>[]),
  ];

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
        overrides: overrides, child: MaterialApp.router(routerConfig: router)));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 250));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Compliance': (() => const ComplianceDashboardScreen(), 'Workouts/wk  '),
    'Admin Console': (() => const AdminDashboardScreen(), 'Workouts Logged'),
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
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-52: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(Router<Object>));
            await close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets(
        'control at ${s}x (860 dp): a signal\'s label and value on '
        'one line', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const ComplianceDashboardScreen());
      final label = t.getRect(find.text('Check-in  ').first);
      final value = t.getRect(find.text('3d ago'));
      expect(value.center.dy, closeTo(label.center.dy, 2));
      expect(value.left, greaterThanOrEqualTo(label.right - 1));
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): the figures three to a row, each '
        'tile 1.55:1 at 1x', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const AdminDashboardScreen());
      Rect tile(String label) => t.getRect(find
          .ancestor(of: find.text(label), matching: find.byType(Container))
          .first);
      final a = tile('Total Users');
      final b = tile('Coaches');
      final c = tile('Clients');
      final d = tile('New this week');
      expect(b.top, closeTo(a.top, 0.5));
      expect(c.top, closeTo(a.top, 0.5));
      expect(d.top, greaterThan(a.bottom), reason: 'the fourth starts a row');
      if (s == 1.0) {
        expect(a.width / a.height, closeTo(1.55, 0.01));
      }
      await close(t);
    });
  }
}
