import 'package:circle_fitness/features/checkins/presentation/checkin_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-25 · two right-aligned items that earlier missions' large-
// text fixes had moved left (the UX-21 defect, outside M17's own changes).
//
// UX-21 listed every `Wrap(alignment: WrapAlignment.spaceBetween)` made
// before M17 as a possible case. Read one by one, Activity's three and AI
// Scan's three already take the full width (SizedBox(width: infinity)) and
// Booking's sits in a stretching Column. Two did not:
//  * Check-ins: an upcoming session's "with <coach>" and its JOIN / PENDING
//    pill (J9) sit in a start-aligned Column, so the pill sat just after the
//    coach's name instead of at the card's right edge.
//  * The coach's Notifications sheet: its header (UX-1) sits in a Column that
//    centres, so the title and "Mark all read" sat together in the middle of
//    the sheet instead of at its two edges.
// Both now use SpreadWrap. At large text they still wrap as before.
//
// Harness: check-ins as a signed-in member over the row-checking PostgREST
// with one booked call. The sheet is in m17_spread_edges_sheet_test.dart (it
// runs with no auth client, as coach_notifications_sheet_failure_test does).
// MOCKED.
// HOW TO SEE IT FAIL: checkin_screen.dart and coach_dashboard_screen.dart from
// cplus-run/mission17/before_copies/ux25/ (failfirst/m17_ux25_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4549';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    final n = DateTime.now();
    server.reads['coaching_calls'] = [
      {
        'id': 'c-1',
        'client_id': _uid,
        'coach_id': 'coach-a',
        'availability_slot_id': null,
        'scheduled_at':
            DateTime(n.year, n.month, n.day + 2, 10).toUtc().toIso8601String(),
        'duration_minutes': 30,
        'call_type': 'check_in',
        'status': 'scheduled',
        'client': {'first_name': 'Jo', 'last_name': 'Park', 'avatar_url': null},
        'coach': {'first_name': 'Avery', 'last_name': 'Stone'},
      },
    ];
  });

  Future<void> pumpFrames(WidgetTester t) async {
    // Check-ins animate without end: never settles.
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // 860 dp at 1x keeps each spread on one line in the test font (about
  // 430 dp on a phone).
  testWidgets(
      'Check-ins at 1x: an upcoming session\'s pill is at the card\'s right '
      'edge', (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: CheckinScreen())));
    await pumpFrames(t);
    expect(find.text('with Coach Avery Stone'), findsWidgets,
        reason: 'premise');
    expectSpreadsReachTheEdge(t, find.byType(CheckinScreen));
    await close(t);
  });
}
