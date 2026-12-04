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

// R1-5 (app half, Phase 5). The vendor event editor saved `price: 0` for an
// event marked NOT free whenever the price was left blank, "0" or unreadable
// (`double.tryParse(...) ?? 0`). Such an event can never be joined:
// create-checkout answers 400 "Event has no price", and 214 refuses the free
// registration of an event whose is_free is false. A paid event now needs a
// price above zero before the form is sent; a free one is unchanged.
//
// Harness: vendor_sheet_pickers_close_with_it_test.dart.

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Iterable<Sent> get _eventWrites => _server.sent.where(
    (s) => s.method != 'GET' && s.url.path.endsWith('/events'));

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
    await t.tap(find.text('New Event'));
    await settleApp(t, 10);
    expect(find.byType(BottomSheet), findsOneWidget, reason: 'premise');
    await t.enterText(find.byType(TextField).first, 'Paid Bootcamp');
    await t.pump();
  }

  Future<void> end(WidgetTester t) async {
    await settleApp(t, 2);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  Future<void> makePaid(WidgetTester t, String price) async {
    await t.tap(find.descendant(
        of: find.byType(BottomSheet), matching: find.byType(Switch)));
    await t.pump();
    final field = find.descendant(
        of: find.byType(BottomSheet),
        matching: find.widgetWithText(TextField, '0'));
    await t.enterText(field, price);
    await t.pump();
  }

  Future<void> create(WidgetTester t) async {
    final button = find.text('Create event');
    await t.ensureVisible(button);
    await t.pump();
    await t.tap(button);
    await settleApp(t, 6);
  }

  for (final price in ['', '0', 'abc']) {
    testWidgets('a paid event with price "$price" is not sent', (t) async {
      await mount(t);
      await makePaid(t, price);
      await create(t);
      expect(_eventWrites, isEmpty,
          reason: 'a paid event at \$0 can never be joined');
      expect(find.byType(BottomSheet), findsOneWidget,
          reason: 'the form stays open to be corrected');
      expect(find.text(paidEventPriceRequired), findsOneWidget);
      await end(t);
    });
  }

  testWidgets('a paid event with a price is sent with it', (t) async {
    await mount(t);
    await makePaid(t, '25');
    await create(t);
    expect(_eventWrites, hasLength(1));
    final body = jsonDecode(_eventWrites.single.body);
    final row = body is List ? body.single as Map : body as Map;
    expect(row['is_free'], isFalse);
    expect(row['price'], 25);
    await end(t);
  });

  testWidgets('control: a free event needs no price', (t) async {
    await mount(t);
    await create(t);
    expect(_eventWrites, hasLength(1));
    await end(t);
  });
}
