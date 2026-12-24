import 'package:circle_fitness/features/habits/presentation/habit_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-28 · Habits at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/hgfit/probe_prefix.log):
//  * the header: Back, "HABITS" and the date, then the Test and Add buttons
//    in one Row — the title had no room left from 2x on 320 dp and at 3x on
//    360 and 390 dp;
//  * the 80 dp dial holds today's count and "of N" — from 2x they no longer
//    fit inside it;
//  * a category header ("NUTRITION", its count, a rule) could not wrap (2x);
//  * a counted habit's card: its streak badge and "Slide to update" could not
//    wrap (in the test font from 1x on 320–360 dp; in a real font from about
//    1.3x on narrow phones), nor the badge's own "N days" at 3x on 320 dp.
// The header's title and buttons, and the badge and "Slide to update", use
// SpreadWrap (UX-21): spread while they fit, the second wraps under when they
// do not. Above 1.3x the dial's figures go under the dial and the stats under
// both (as Insights', UX-27). A category's name and a badge's days are
// Flexible. Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST with a simple
// habit and a counted one (target 8); the local-notifications plugin answered
// as habits_keep_their_owner_test does. MOCKED.
// HOW TO SEE IT FAIL: habit_screen.dart, widgets/habit_card.dart and
// widgets/streak_badge.dart from cplus-run/mission17/before_copies/ux28/
// (failfirst/m17_ux28_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4553';
const _counted = 'Drink three litres of water every single day';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dexterous.com/flutter/local_notifications'),
            (call) async => call.method == 'initialize' ? true : null);
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server.reset();
    server.reads['client_habits'] = [
      {
        'id': 'h1',
        'client_id': _uid,
        'name': _counted,
        'target_value': 8,
        'unit': 'glasses',
        // First on the screen: at 3x on narrow phones a later category lies
        // beyond what the lazy list builds.
        'category': 'health',
        'emoji': '💧',
      },
      {
        'id': 'h2',
        'client_id': _uid,
        'name': 'Stretch',
        'target_value': 1,
        'unit': 'times',
        'category': 'nutrition',
        'emoji': '🧘',
      },
    ];
    server.reads['habit_logs'] = <Object>[];
  });

  Future<void> open(WidgetTester t) async {
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: HabitScreen())));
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

  /// The 80 dp dial: the Stack that holds its painter.
  Rect dial(WidgetTester t) {
    for (final e in find
        .ancestor(of: find.byType(CustomPaint), matching: find.byType(Stack))
        .evaluate()) {
      final r = t.getRect(find.byWidget(e.widget));
      if (r.width == 80 && r.height == 80) return r;
    }
    fail('premise: the 80 dp dial is on screen');
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 4, s);
        await open(t);
        expect(find.text(_counted), findsOneWidget, reason: 'premise');
        expect(find.text('Slide to update'), findsOneWidget,
            reason: 'premise: a counted habit');
        expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
            reason: 'THE defect: a row overflowed');
        expectTextNotShrunk(t, find.byType(MaterialApp), s);
        // M17 · UX-48: and no chip's words cut off by its strip.
        expectStripTextNotClipped(t, find.byType(MaterialApp));
        // M17 · UX-50: nor any text's, anywhere on the screen.
        expectNoTextClipped(t, find.byType(MaterialApp));
        await close(t);
      });
    }
  }

  for (final s in [2.0, 3.0]) {
    testWidgets(
        'at ${s}x on 320 dp: the dial\'s figures are shown whole, under the '
        'dial', (t) async {
      fitWindow(t, 320, 568 * 4, s);
      await open(t);
      final d = dial(t);
      for (final text in ['of 2']) {
        expectWholeOnOneLine(t, find.text(text));
        expect(t.getRect(find.text(text)).top, greaterThanOrEqualTo(d.bottom),
            reason: 'the figures are under the dial');
      }
      expect(t.getRect(find.text('Adherence')).top,
          greaterThan(t.getRect(find.text('of 2')).bottom),
          reason: 'the stats are under the figures');
      await close(t);
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets('control at ${s}x (860 dp): as before', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t);
      // The header: the buttons at the right, beside the title.
      final habits = t.getRect(find.text('HABITS'));
      final add = t.getRect(find.text('Add'));
      expect(add.left, greaterThan(habits.right + 200));
      expect(add.top, lessThan(habits.bottom + 40),
          reason: 'the buttons are beside the title, not under it');
      // The dial's figures inside it; the stats beside it.
      final d = dial(t);
      final of = t.getRect(find.text('of 2'));
      expect(d.contains(of.center), isTrue,
          reason: 'the figures are inside the dial');
      expect(t.getRect(find.text('Adherence')).left, greaterThan(d.right));
      // A counted habit: its streak badge and "Slide to update" on one line,
      // at the two ends.
      final badge = t.getRect(find.text('0 days').first);
      final slide = t.getRect(find.text('Slide to update'));
      expect(slide.center.dy, closeTo(badge.center.dy, 4));
      expect(slide.left, greaterThan(badge.right + 200));
      // A category header: its name and its count on one line.
      final name = t.getRect(find.text('NUTRITION'));
      final count = t.getRect(find.text('0/1').last);
      expect(count.center.dy, closeTo(name.center.dy, 1));
      expect(count.left, greaterThan(name.right));
      await close(t);
    });
  }
}
