import 'dart:ui' show SemanticsAction, Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';
import '../support/fit_matrix.dart';

// Mission 17 · UX-44 · the Vendor Portal at large text and on narrow phones.
//
// Found by a fit-matrix sweep (cplus-run/mission17/ux44/probe_vendor_v1.log):
// the portal with one event, and its New Event sheet, overflowed from 1.3x on
// 320–360 dp and from 2x everywhere (the sheet already at 1x on 320 dp):
//  * an event's date line — an icon and a text that could not wrap
//    (vendor_portal_screen.dart:422);
//  * its two pills, "12 / 50" and the price, side by side in a Row (:440);
//  * the sheet's date picker line (:848) and "Free event" beside a Spacer and
//    its switch (:860).
// The date lines and "Free event" take the rest of their line and wrap; the
// pills go onto a second line when they do not fit side by side, and a pill's
// words wrap inside it. Nothing is shrunk.
//
// Harness: RM-6's — the real portal signed in as a vendor (account app), one
// paid event with a capacity. MOCKED.
// HOW TO SEE IT FAIL: vendor_portal_screen.dart from
// cplus-run/mission17/before_copies/ux44/ (failfirst/m17_ux44_prefix.log).

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();
const _title = 'Riverside Sunrise Bootcamp and Community Breakfast';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, _store);
    Supabase.instance.client.auth.onAuthStateChange
        .listen((_) {}, onError: (Object _) {});
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    _server.rows['events:$acctA'] = [
      {
        'id': 'ev-a',
        'vendor_id': acctA,
        'title': _title,
        'event_date': '2026-12-20T09:00:00Z',
        'location': 'Riverside Park North Pavilion',
        'is_free': false,
        'price': 24.5,
        'max_capacity': 50,
        'event_registrations': [
          {'count': 12}
        ],
      }
    ];
  });

  Future<void> mount(WidgetTester t) async {
    await t.runAsync(signOut);
    await t.runAsync(() => signInAs(acctA));
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const VendorPortalScreen()),
      GoRoute(
          path: '/login',
          builder: (_, __) => const Scaffold(body: Text('SIGN-IN'))),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(
        ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await settleApp(t, 4);
  }

  Future<void> openNew(WidgetTester t) async {
    final b = find.text('New Event');
    await t.ensureVisible(b);
    await t.pump();
    await t.tap(b);
    await settleApp(t, 10);
    expect(find.byType(BottomSheet), findsOneWidget, reason: 'premise');
  }

  Future<void> end(WidgetTester t) async {
    await settleApp(t, 2);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets(
          '$w dp at ${s}x: the portal and its event fit, nothing '
          'shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 4, s);
        await mount(t);
        expect(find.text(_title), findsOneWidget, reason: 'premise');
        expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
            reason: 'THE defect: a row of the event card overflowed');
        expectTextNotShrunk(t, find.byType(Router<Object>), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(Router<Object>));
        await end(t);
      });

      testWidgets('$w dp at ${s}x: the New Event sheet fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await mount(t);
        await openNew(t);
        expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
            reason: 'THE defect: a row of the sheet overflowed');
        expectTextNotShrunk(t, find.byType(Router<Object>), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(Router<Object>));
        await end(t);
      });
    }
  }

  // Controls: at 1x on a wide phone the card and the sheet read as before.
  testWidgets(
      'control at 1x (860 dp): the pills side by side, the date on '
      'its line, the switch at the right of "Free event"', (t) async {
    fitWindow(t, 860, 3000, 1.0);
    await mount(t);
    final reg = t.getRect(find.text('12 / 50'));
    final price = t.getRect(find.text(r'$24.50'));
    expect((reg.center.dy - price.center.dy).abs(), lessThan(4),
        reason: 'one line');
    expect(price.left, greaterThan(reg.right));
    expect(price.left - reg.right, lessThan(60),
        reason: 'side by side, not spread apart');
    final icon = t.getRect(find.byIcon(Icons.event).first);
    final date = t.getRect(find.textContaining('Dec 20').first);
    expect((icon.center.dy - date.center.dy).abs(), lessThan(4));
    expect(date.left - icon.right, lessThan(10));
    await openNew(t);
    final free = t.getRect(find.text('Free event'));
    final sw = t.getRect(find.byType(Switch));
    expect((free.center.dy - sw.center.dy).abs(), lessThan(8));
    // The label's box (Expanded) reaches the switch; the switch is after it.
    expect(sw.left, greaterThanOrEqualTo(free.right));
    await end(t);
  });

  // M17 · UX-56: the switch had no name — a screen reader said "switch, off"
  // with nothing about what it was. Merged with the label drawn beside it.
  testWidgets(
      '"Free event" is one switch a screen reader names, with its state',
      (t) async {
    fitWindow(t, 860, 3000, 1.0);
    await mount(t);
    await openNew(t);
    expect(find.text('Free event'), findsOneWidget, reason: 'premise');
    final f = find.semantics.byPredicate((n) {
      final d = n.getSemanticsData();
      return d.label == 'Free event' &&
          d.flagsCollection.isToggled != Tristate.none;
    });
    expect(f, findsOne, reason: 'no switch named "Free event"');
    expect(
        f.evaluate().single.getSemanticsData().hasAction(SemanticsAction.tap),
        isTrue,
        reason: 'a screen reader cannot press it');
    await end(t);
  });
}
