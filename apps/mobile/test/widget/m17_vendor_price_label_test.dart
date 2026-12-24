import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// Mission 17 · MNY-2 · a vendor's event shows its price as it is charged.
//
// The vendor portal's event card showed an event's price with
// `toStringAsFixed(0)`: an event of $12.50 (since MNY-1 the editor reads
// cents) read "$13". It is now shown as the price field shows it: whole
// dollars as before, anything else to the cent.
//
// Harness: m17_vendor_price_read_test's — the real vendor portal, a signed-in
// vendor and the account harness's PostgREST, which lists the vendor's
// events. MOCKED.
// HOW TO SEE IT FAIL: vendor_portal_screen.dart and decimal_input.dart from
// cplus-run/mission17/before_copies/mny2/ (failfirst/m17_mny2_prefix.log).

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Map<String, Object?> _event(num price) => {
      'id': 'ev-1',
      'vendor_id': acctA,
      'title': 'Sunrise Bootcamp',
      'event_date': '2027-01-09T09:00:00Z',
      'location': 'North Pavilion',
      'is_free': false,
      'price': price,
      'event_registrations': [
        {'count': 0}
      ],
    };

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

  for (final (name, price, shown) in [
    ('an event of \$12.50 shows "\$12.50"', 12.5, r'$12.50'),
    ('control: an event of \$15 shows "\$15", as before', 15, r'$15'),
  ]) {
    testWidgets(name, (t) async {
      _server.rows['events:$acctA'] = [_event(price)];
      await mount(t);
      expect(find.text('Sunrise Bootcamp'), findsOneWidget, reason: 'premise');
      expect(find.text(shown), findsOneWidget,
          reason: 'THE defect: the event\'s price was rounded');
      await end(t);
    });
  }
}
