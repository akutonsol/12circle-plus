import 'package:circle_fitness/features/notifications/presentation/notifications_screen.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-29 · Notifications and Women's Health at large text.
//
// Found by the fit-matrix sweep of UX-27 (cplus-run/mission17/hgfit/
// probe_prefix.log):
//  * Notifications: the top bar — Back, "Notifications" and "Mark all read"
//    in one Row with a Spacer — overflowed at every size in the test font (in
//    a real font from about 1x on a 320 dp phone); a card's type and its
//    "Unread · 11:56" from 1.3x on 320 dp and 2x everywhere; a group header's
//    "TODAY" and "1 NEW" at 3x on 320 dp.
//  * Women's Health: the 84 dp cycle ring holds "Day" and the day — from 2x
//    they no longer fit inside it; beside the ring the phase's name
//    ("Follicular") could not wrap; nor a recommendation's title (3x).
// The top bar and a card's type line use SpreadWrap (UX-21): spread while
// they fit, the second wraps under when they do not. Above 1.3x the ring's
// figures go under the ring and the phase under both (as Insights' and
// Habits', UX-27/28). The other labels are Flexible / Expanded. Nothing is
// shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST with one unread
// notification; the cycle service replaced by a fake with two periods, the
// latest ten days ago (day 11, follicular). MOCKED.
// HOW TO SEE IT FAIL: notifications_screen.dart and womens_health_screen.dart
// from cplus-run/mission17/before_copies/ux29/ (failfirst/m17_ux29_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4554';
const _title = 'Coach Alexandria-Josephine replied to your check-in';

String _day(int ago) => DateTime.now()
    .subtract(Duration(days: ago))
    .toIso8601String()
    .split('T')[0];

class _Cycle implements CycleService {
  @override
  Future<Map<String, dynamic>?> getSettings() async =>
      {'avg_cycle_length': 28, 'avg_period_length': 5};
  @override
  Future<List<Map<String, dynamic>>> getPeriods({int limit = 12}) async => [
        {'id': 'p1', 'start_date': _day(10), 'end_date': _day(5)},
        {'id': 'p0', 'start_date': _day(38), 'end_date': _day(33)},
      ];
  @override
  Future<Map<String, dynamic>?> getSymptomsForDate(DateTime date) async => null;
  @override
  Future<List<Map<String, dynamic>>> getRecentSymptoms(
          {int limit = 14}) async =>
      [];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.reads['notifications'] = [
      {
        'id': 'n1',
        'recipient_id': _uid,
        'type': 'general',
        'title': _title,
        'body': 'Two sessions is fine; keep the protein up.',
        'read': false,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      },
    ];
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    await t.pumpWidget(ProviderScope(overrides: [
      cycleServiceProvider.overrideWithValue(_Cycle()),
    ], child: MaterialApp(home: screen)));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// The 84 dp cycle ring: the Stack that holds its progress indicator.
  Rect ring(WidgetTester t) => t.getRect(find
      .ancestor(
          of: find.byType(CircularProgressIndicator),
          matching: find.byType(Stack))
      .first);

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Notifications': (() => const NotificationsScreen(), _title),
    "Women's Health": (() => const WomensHealthScreen(), 'Follicular'),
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
            expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(MaterialApp), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(MaterialApp));
            await close(t);
          });
        }
      }
    });
  }

  for (final s in [2.0, 3.0]) {
    testWidgets(
        'at ${s}x on 320 dp: the cycle day is shown whole, under its ring',
        (t) async {
      fitWindow(t, 320, 568 * 4, s);
      await open(t, const WomensHealthScreen());
      final r = ring(t);
      expect(r.size, const Size(84, 84), reason: 'premise: the ring');
      for (final text in ['Day', '11']) {
        expect(find.text(text), findsOneWidget, reason: text);
        expectWholeOnOneLine(t, find.text(text));
        expect(t.getRect(find.text(text)).top, greaterThanOrEqualTo(r.bottom),
            reason: '$text is under the ring');
      }
      expect(t.getRect(find.text('Follicular')).top,
          greaterThan(t.getRect(find.text('11')).bottom),
          reason: 'the phase is under the day');
      await close(t);
    });
  }

  /// [b] is on [a]'s line, well to its right. Measured from [a]'s start: a
  /// label that fills its row (Expanded) has a box as wide as the row.
  void spread(WidgetTester t, Finder a, Finder b, {double tolerance = 1}) {
    final ra = t.getRect(a);
    final rb = t.getRect(b);
    expect(rb.center.dy, closeTo(ra.center.dy, tolerance), reason: 'one line');
    expect(rb.left, greaterThan(ra.left + 400), reason: 'at the right');
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets('control at ${s}x (860 dp): Notifications as before',
        (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const NotificationsScreen());
      spread(t, find.text('Notifications'), find.text('Mark all read'),
          tolerance: 2);
      expect(t.getRect(find.text('Mark all read')).right,
          greaterThan(860 - 16 - 40),
          reason: 'at the right edge');
      spread(t, find.text('TODAY'), find.text('1 NEW'));
      spread(t, find.text('GENERAL'), find.textContaining('Unread'));
      await close(t);
    });

    testWidgets('control at ${s}x (860 dp): Women\'s Health as before',
        (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const WomensHealthScreen());
      final r = ring(t);
      expect(r.contains(t.getRect(find.text('Day')).center), isTrue,
          reason: 'the figures are inside the ring');
      expect(r.contains(t.getRect(find.text('11')).center), isTrue);
      expect(t.getRect(find.text('Follicular')).left, greaterThan(r.right),
          reason: 'the phase is beside the ring');
      await close(t);
    });
  }
}
