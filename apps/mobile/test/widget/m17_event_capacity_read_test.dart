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

// Mission 17 · RM-6 · a vendor's event capacity is saved as typed, or refused.
//
// The editor read Capacity with `int.tryParse`, and null means "no limit": a
// typo ("5O", "50 people", "1,000", "-5") created an event anyone could join
// without end, and on an event that HAD a capacity, the edit sent
// max_capacity: null and removed it. Now it is read as a whole number is
// everywhere (decimal_input.dart: parseWholeNumberInput, at most six digits);
// one that cannot be read is said on the field, in numberInputProblem's
// words, and nothing is sent. A BLANK capacity is still "no limit", as the
// field's label ("optional") and hint say.
//
// Harness: vendor_paid_event_needs_a_price_test.dart. MOCKED.
// HOW TO SEE IT FAIL: vendor_portal_screen.dart from
// cplus-run/mission17/before_copies/rm6/.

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

  Finder capacityField() => find.descendant(
      of: find
          .ancestor(
              of: find.text('Capacity (optional)'),
              matching: find.byType(Column))
          .first,
      matching: find.byType(TextField));

  Future<void> tapButton(WidgetTester t, String text) async {
    final button = find.text(text);
    await t.ensureVisible(button);
    await t.pump();
    await t.tap(button);
    await settleApp(t, 6);
  }

  /// A new free event, titled, with [capacity] typed.
  Future<void> newEvent(WidgetTester t, String capacity) async {
    await mount(t);
    await t.tap(find.text('New Event'));
    await settleApp(t, 10);
    expect(find.byType(BottomSheet), findsOneWidget, reason: 'premise');
    await t.enterText(find.byType(TextField).first, 'Open Bootcamp');
    await t.enterText(capacityField(), capacity);
    await t.pump();
  }

  for (final typed in ['5O', '50 people', '1,000', '-5']) {
    testWidgets('a new event with capacity "$typed" is refused and said',
        (t) async {
      await newEvent(t, typed);
      await tapButton(t, 'Create event');
      expect(_eventWrites, isEmpty,
          reason: 'THE defect: created with no capacity (or -5) — '
              '${_eventWrites.map(_row).toList()}');
      expect(
          find.textContaining('Check the capacity: "$typed"'), findsOneWidget);
      await end(t);
    });
  }

  testWidgets(
      'an event of 50 edited to "5O" keeps its capacity: refused, '
      'nothing sent', (t) async {
    _server.rows['events:$acctA'] = [
      {
        'id': 'ev-a',
        'vendor_id': acctA,
        'title': 'Alba Bootcamp',
        'event_date': '2026-12-20T09:00:00Z',
        'is_free': true,
        'price': 0,
        'max_capacity': 50,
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
    expect(t.widget<TextField>(capacityField()).controller!.text, '50',
        reason: 'premise');
    await t.enterText(capacityField(), '5O');
    await tapButton(t, 'Save changes');
    expect(_eventWrites, isEmpty,
        reason: 'THE defect: max_capacity null sent — the limit removed: '
            '${_eventWrites.map(_row).toList()}');
    expect(find.textContaining('Check the capacity: "5O"'), findsOneWidget);
    await end(t);
  });

  testWidgets('control: "40" is sent as 40; blank is no limit, as before',
      (t) async {
    await newEvent(t, '40');
    await tapButton(t, 'Create event');
    expect(_row(_eventWrites.single)['max_capacity'], 40);
    await end(t);
    _server.reset();
    _server.rows['events:$acctA'] = [];
    await newEvent(t, '');
    await tapButton(t, 'Create event');
    expect(_row(_eventWrites.single)['max_capacity'], isNull);
    await end(t);
  });
}
