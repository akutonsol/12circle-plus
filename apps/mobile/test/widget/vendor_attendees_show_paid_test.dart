import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// R2-F1 (payment review 2): a member could register itself for a PAID event
// without paying (migration 214 closes that on the server). The host's
// attendee list (vendor_service.dart getRegistrations) never read
// `event_registrations.paid`, so the host could not tell an attendee who paid
// from one who did not. It reads it now, and a paid event's attendee rows say
// "Paid" / "Not paid".

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, _store);
    Supabase.instance.client.auth.onAuthStateChange.listen((_) {}, onError: (Object _) {});
  });

  Future<void> open(WidgetTester t, {required bool isFree}) async {
    _server.reset();
    _server.rows['events:$acctA'] = [
      {
        'id': 'ev-a', 'vendor_id': acctA, 'title': 'Paid Workshop',
        'event_date': '2026-12-05T09:00:00Z', 'is_free': isFree, 'price': isFree ? 0 : 25,
        'event_registrations': [{'count': 2}],
      }
    ];
    _server.rows['event_registrations:$acctA'] = [
      {'id': 'r1', 'event_id': 'ev-a', 'user_id': 'att-1', 'status': 'registered',
       'checked_in_at': null, 'registered_at': '2026-11-20T10:00:00Z', 'paid': true},
      {'id': 'r2', 'event_id': 'ev-a', 'user_id': 'att-2', 'status': 'confirmed',
       'checked_in_at': null, 'registered_at': '2026-11-21T10:00:00Z', 'paid': false},
    ];
    _server.rows['event_attendee_profiles:$acctA'] = [
      {'id': 'att-1', 'first_name': 'Ada', 'last_name': 'Payer', 'email': 'ada@x.test'},
      {'id': 'att-2', 'first_name': 'Bo', 'last_name': 'Freeloader', 'email': 'bo@x.test'},
    ];
    t.view.physicalSize = const Size(900, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(signOut);
    await t.runAsync(() => signInAs(acctA));
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const VendorPortalScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await settleApp(t, 4);
    await t.tap(find.text('Paid Workshop'));
    await settleApp(t, 6);
    expect(find.text('Ada Payer'), findsOneWidget, reason: 'premise');
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('a paid event: the host reads `paid` and sees who paid and who did not', (t) async {
    await open(t, isFree: false);
    final read = _server.sent.firstWhere((s) =>
        s.method == 'GET' && s.url.path.endsWith('/event_registrations'));
    expect(read.url.queryParameters['select']!.split(',').map((c) => c.trim()), contains('paid'),
        reason: 'THE defect: the attendee list never read paid');
    expect(find.text('Paid'), findsOneWidget);
    expect(find.text('Not paid'), findsOneWidget,
        reason: 'an attendee who registered without paying is shown as such');
    await end(t);
  });

  testWidgets('a free event shows no payment state', (t) async {
    await open(t, isFree: true);
    expect(find.text('Paid'), findsNothing);
    expect(find.text('Not paid'), findsNothing);
    await end(t);
  });
}
