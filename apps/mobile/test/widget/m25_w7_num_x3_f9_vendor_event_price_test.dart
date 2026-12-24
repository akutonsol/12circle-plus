import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// Mission 25 · W7 · NUM-X3-F9 (REVIEW_I4_X3 F9), the vendor's own event
// list (vendor_portal_screen.dart:343).
//
// `events.price` is an unconstrained numeric the vendor writes; PostgREST
// sends a stored NaN / ±Infinity as "NaN" / "Infinity". The portal's event
// card read it `as num?` and threw in build, so the vendor's own list lost
// that event. It now reads it with finiteNumberOrNull (recorded): an
// unreadable price is the existing `?? 0` ("$0" on a paid event's pill, as
// M24 NUM-01's "$0/mo"; a free event still says "Free").
//
// NOT changed (OWNER, the M23-M22N1-F3 question): the event EDITOR's prefill
// (:805), where reading an unreadable stored price as 0 would let Save write
// 0 over it.
//
// Harness: m17_vendor_portal_fit_test's (the real portal, signed in as a
// vendor through support/account_app.dart). MOCKED.
// HOW TO SEE IT FAIL: vendor_portal_screen.dart from
// cplus-run/mission25/impl/W7/before/ (logs/NUM-X3-F9_before.log).

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Map<String, Object?> _event(String id, String title, Object? price,
        {bool free = false}) =>
    {
      'id': id,
      'vendor_id': acctA,
      'title': title,
      'event_date': '2026-12-20T09:00:00Z',
      'location': 'Riverside Park',
      'is_free': free,
      'price': price,
      'max_capacity': 50,
      'event_registrations': [
        {'count': 12}
      ],
    };

void main() {
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, _store);
    Supabase.instance.client.auth.onAuthStateChange
        .listen((_) {}, onError: (Object _) {});
  });

  setUp(() {
    _server.reset();
    reported.clear();
    setFailureSink(reported.add);
    addTearDown(resetFailureSink);
  });

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  Future<void> mount(WidgetTester t, List<Map<String, Object?>> events) async {
    _server.rows['events:$acctA'] = events;
    await t.binding.setSurfaceSize(const Size(800, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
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

  for (final bad in ['NaN', 'Infinity']) {
    testWidgets(
        'THE defect: an own paid event priced "$bad" — its card builds, at '
        'the existing no-price \$0, recorded', (t) async {
      await mount(t, [
        _event('ev-odd', 'Odd Bootcamp', bad),
        _event('ev-ok', 'Sunrise Run', 24.5),
      ]);
      expect(t.takeException(), isNull,
          reason: 'NUM-X3-F9: "$bad" as num? threw in build '
              '(vendor_portal_screen:343)');
      expect(find.text('Odd Bootcamp'), findsOneWidget);
      expect(find.text(r'$0'), findsOneWidget);
      expect(find.text(r'$24.50'), findsOneWidget, reason: 'control');
      expect(notFinite(), contains(contains('events.price ev-odd')));
      await end(t);
    });
  }

  testWidgets(
      'CONTROL: readable prices and a free event are shown as before, '
      'nothing recorded', (t) async {
    await mount(t, [
      _event('ev-ok', 'Sunrise Run', 24.5),
      _event('ev-free', 'Park Yoga', 0, free: true),
    ]);
    expect(find.text(r'$24.50'), findsOneWidget);
    expect(find.text('Free'), findsOneWidget);
    expect(notFinite(), isEmpty);
    await end(t);
  });
}
