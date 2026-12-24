import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// Mission 17 · MNY-1 · a vendor's event price is sent as typed, or refused.
//
// R1-5 read the price with `double.tryParse` after turning every comma into a
// point, so "12,50" read as 12.5 — and "1,200" (a thousands separator) read as
// 1.2: a $1,200 event went out at $1.20. And a stored price was put back in
// its field rounded to whole dollars, so editing a $12.50 event and saving it
// wrote $13. Now the price is read as every price is (decimal_input.dart):
// "12,50" is still 12.5, "1,200" is refused with R1-5's own message (the
// field's error; its test pins that message for anything unreadable), and the
// stored price is shown with its cents.
//
// Harness: vendor_paid_event_needs_a_price_test.dart. MOCKED.
// HOW TO SEE IT FAIL: vendor_portal_screen.dart from
// cplus-run/mission17/before_copies/mny1/.

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Iterable<Sent> get _eventWrites => _server.sent
    .where((s) => s.method != 'GET' && s.url.path.endsWith('/events'));

Map _row(Sent s) {
  final body = jsonDecode(s.body);
  return body is List ? body.single as Map : body as Map;
}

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
    _server.rows['events:$acctA'] = [];
  });

  Future<void> mount(WidgetTester t) async {
    t.view.physicalSize = const Size(900, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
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

  Future<void> end(WidgetTester t) async {
    await settleApp(t, 2);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  /// A new paid event, titled, with [price] typed.
  Future<void> newPaid(WidgetTester t, String price) async {
    await mount(t);
    await t.tap(find.text('New Event'));
    await settleApp(t, 10);
    expect(find.byType(BottomSheet), findsOneWidget, reason: 'premise');
    await t.enterText(find.byType(TextField).first, 'Paid Bootcamp');
    await t.tap(find.descendant(
        of: find.byType(BottomSheet), matching: find.byType(Switch)));
    await t.pump();
    await t.enterText(
        find.descendant(
            of: find.byType(BottomSheet),
            matching: find.widgetWithText(TextField, '0')),
        price);
    await t.pump();
  }

  Future<void> tapButton(WidgetTester t, String text) async {
    final button = find.text(text);
    await t.ensureVisible(button);
    await t.pump();
    await t.tap(button);
    await settleApp(t, 6);
  }

  testWidgets('"1,200" is refused, never sent as 1.2', (t) async {
    await newPaid(t, '1,200');
    await tapButton(t, 'Create event');
    expect(_eventWrites, isEmpty,
        reason: r'THE defect: sent at $1.20 — '
            '${_eventWrites.map(_row).toList()}');
    expect(find.text(paidEventPriceRequired), findsOneWidget);
    await end(t);
  });

  testWidgets(r'a stored $12.50 shows 12.50; saved unchanged it stays 12.5',
      (t) async {
    _server.rows['events:$acctA'] = [
      {
        'id': 'ev-a',
        'vendor_id': acctA,
        'title': 'Alba Bootcamp',
        'event_date': '2026-12-20T09:00:00Z',
        'is_free': false,
        'price': 12.5,
        'event_registrations': [
          {'count': 0}
        ],
      }
    ];
    await mount(t);
    await t.tap(find.byIcon(Icons.more_horiz));
    await settleApp(t, 10);
    await t.tap(find.text('Edit'));
    await settleApp(t, 10);
    expect(find.text('Edit Event'), findsOneWidget, reason: 'premise');
    expect(
        find.descendant(
            of: find.byType(BottomSheet),
            matching: find.widgetWithText(TextField, '12.50')),
        findsOneWidget,
        reason: 'THE defect: shown as 13');
    await tapButton(t, 'Save changes');
    expect(_eventWrites, hasLength(1), reason: 'premise: saved');
    expect(_row(_eventWrites.single)['price'], 12.5,
        reason: r'THE defect: saved as $13');
    await end(t);
  });

  testWidgets('control: "12,50" is still sent as 12.5 (R1-5)', (t) async {
    await newPaid(t, '12,50');
    await tapButton(t, 'Create event');
    expect(_eventWrites, hasLength(1));
    expect(_row(_eventWrites.single)['price'], 12.5);
    await end(t);
  });
}
