import 'dart:async';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-25 · the coach's Notifications sheet header (see
// m17_spread_edges_test.dart for the defect class).
//
// The header (UX-1) is a spaceBetween Wrap in a Column that centres, so it
// was only as wide as its items: the title and "Mark all read" / "Clear all"
// sat together in the middle of the sheet instead of at its two edges. It now
// uses SpreadWrap.
//
// Harness: as coach_notifications_sheet_failure_test — no auth client, the
// dashboard's reads overridden, the list fed after the dashboard settles.
// MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission17/before_copies/ux25/ (failfirst/m17_ux25_prefix.log).

void main() {
  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // As coach_notifications_sheet_failure_test: the list arrives after the
  // dashboard has settled, then the sheet opens.
  Future<Finder> openSheet(WidgetTester t, {required bool unread}) async {
    final live = StreamController<List<Map<String, dynamic>>>();
    addTearDown(() => unawaited(live.close()));
    await t.pumpWidget(ProviderScope(
      overrides: [
        coachClientsProvider.overrideWith((ref) async => const []),
        clientCheckinsProvider.overrideWith((ref) async => const []),
        clientWorkoutLogsProvider.overrideWith((ref) async => const []),
        coachNotificationsProvider.overrideWith((ref) => live.stream),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        sentInvitesProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: CoachDashboardScreen()),
    ));
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await t.pump();
      }
      await t.pump(const Duration(milliseconds: 400));
    }

    await settle();
    // With [unread], one unread and one read: both header actions apply.
    live.add([
      for (final (id, read) in [('n-1', !unread), ('n-2', true)])
        {
          'id': id,
          'title': 'New client $id',
          'body': 'Jo signed up',
          'read': read,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        },
    ]);
    await settle();
    await t.tap(find.byIcon(Icons.notifications_outlined));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('Clear all'), findsOneWidget, reason: 'premise');
    expect(find.text('Mark all read'), unread ? findsOneWidget : findsNothing,
        reason: 'premise');
    return find.ancestor(
        of: find.text('Clear all'), matching: find.byType(BottomSheet));
  }

  // The sheet is at most 600 dp wide: with an unread row the header (title,
  // "1 new", "Mark all read", "Clear all") is two lines in the test font,
  // about twice a phone font's width. With every row read it is one line.
  testWidgets(
      'the Notifications sheet at 1x, every row read: the title and "Clear '
      'all" at its two edges', (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    final seen = recordOverflows();
    final sheet = await openSheet(t, unread: false);
    expectSpreadsReachTheEdge(t, sheet);
    // The header's own box: the sheet's content is at most 600 dp, centred.
    final header = t.getRect(find
        .ancestor(
            of: find.text('Clear all'),
            matching: find.byWidgetPredicate(
                (w) => w is Wrap && w.alignment == WrapAlignment.spaceBetween))
        .first);
    final title = t.getRect(find.text('Notifications').last);
    final clear = t.getRect(find.text('Clear all'));
    expect(header.width, greaterThan(500), reason: 'the sheet\'s width');
    expect(title.left, closeTo(header.left, 0.5), reason: 'title at the left');
    expect(clear.right, greaterThan(header.right - 20),
        reason: '"Clear all" at the right (its button has 8 dp padding)');
    expect(overflowsIn(t, seen, sheet), isEmpty);
    await close(t);
  });

  // Control. coach_notifications_sheet_failure_test runs in the default
  // 800 x 600 window with an unread row and tolerates an overflow of this
  // header ("a pre-existing layout issue, reported separately" — found in no
  // record). It does not occur here, before or after UX-25.
  testWidgets(
      'control: the header with an unread row at 800 x 600, 1x: nothing '
      'overflows', (t) async {
    fitWindow(t, 800, 600, 1.0);
    final seen = recordOverflows();
    final sheet = await openSheet(t, unread: true);
    expect(overflowsIn(t, seen, sheet), isEmpty);
    await close(t);
  });
}
