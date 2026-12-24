import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// Mission 19 · test gap S12-7 (M18 review S12 on S11-2) · the vendor's
// check-in toggle after its write answers.
//
// M18 S11-2 kept the row busy until the attendee list is read back. Its test
// held the re-read and checked a second tap sent nothing; it did not check
// what happens when the re-read lands (the row reads "In" and is free again),
// and the write-failure branch had no test at all:
// - a refused write is said ("Couldn't save the check-in — …"), recorded
//   once (EventAttendeesScreen.setCheckedIn), the stored list is read again,
//   and the row is free for another try — not stuck busy, not shown as in.
//
// The code is already fixed (M18 S11-2 / VM-8); these tests are shown to
// guard it by mutants (post/testgaps/mut_s12_7_*.log).
//
// MOCKED: as m18_vendor_attendees_fresh_and_checkin_test (AccountServer, the
// real auth client, a signed-in vendor).

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Map<String, Object?> _reg({String? checkedIn}) => {
      'id': 'r1',
      'event_id': 'ev-a',
      'user_id': 'att-1',
      'status': 'registered',
      'checked_in_at': checkedIn,
      'registered_at': '2026-11-20T10:00:00Z',
      'paid': false,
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
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  int regReads() => _server.sent
      .where((s) => s.method == 'GET' && s.name == 'event_registrations')
      .length;
  int checkInWrites() => _server.sent
      .where((s) => s.method == 'PATCH' && s.name == 'event_registrations')
      .length;

  Future<void> openAttendees(WidgetTester t) async {
    _server.reset();
    _server.rows['events:$acctA'] = [
      {
        'id': 'ev-a',
        'vendor_id': acctA,
        'title': 'Saturday Bootcamp',
        'event_date': '2026-12-05T09:00:00Z',
        'is_free': true,
        'price': 0,
        'event_registrations': [
          {'count': 1}
        ],
      }
    ];
    _server.rows['event_registrations:$acctA'] = [_reg()];
    _server.rows['event_attendee_profiles:$acctA'] = [
      {
        'id': 'att-1',
        'first_name': 'Ada',
        'last_name': 'Early',
        'email': 'ada@x.test'
      },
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
    await t.pumpWidget(
        ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await settleApp(t, 4);
    await t.tap(find.text('Saturday Bootcamp'));
    await settleApp(t, 6);
    expect(find.text('Ada Early'), findsOneWidget,
        reason: 'premise: the list is open');
    reported.clear(); // only what the check-in records
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('when the list is read back the row reads "In" and is free',
      (t) async {
    await openAttendees(t);
    final reread =
        _server.holds['GET event_registrations:$acctA'] = Completer<void>();
    await t.tap(find.text('Check in'));
    await settleApp(t, 3);
    expect(checkInWrites(), 1, reason: 'premise: the write was sent');
    // The server now holds the check-in; the re-read brings it back.
    _server.rows['event_registrations:$acctA'] = [
      _reg(checkedIn: '2026-12-05T09:05:00Z')
    ];
    _server.holds.remove('GET event_registrations:$acctA');
    reread.complete();
    await settleApp(t, 8);
    expect(find.text('In'), findsOneWidget,
        reason: 'the stored check-in is shown once read back');
    expect(find.text('Check in'), findsNothing);
    // Free again: a tap un-checks (one more write), as a fresh row would.
    await t.tap(find.text('In'));
    await settleApp(t, 8);
    expect(checkInWrites(), 2, reason: 'the row was left busy');
    expect(reported, isEmpty);
    await end(t);
  });

  testWidgets(
      'a refused write is said, recorded once, the list read again, and the '
      'row free for another try', (t) async {
    await openAttendees(t);
    final readsBefore = regReads();
    _server.fails['PATCH event_registrations'] = 500;
    await t.tap(find.text('Check in'));
    await settleApp(t, 8);
    expect(checkInWrites(), 1, reason: 'premise: the write was sent');
    expect(find.textContaining("Couldn't save the check-in"), findsOneWidget,
        reason: 'the vendor is told the check-in was not saved');
    expect(reported.map((f) => f.origin), ['EventAttendeesScreen.setCheckedIn'],
        reason: 'recorded once');
    expect(regReads(), greaterThan(readsBefore),
        reason: 'the stored state is read again after a failure');
    expect(find.text('Check in'), findsOneWidget,
        reason: 'not shown as checked in: nothing was saved');
    expect(find.text('In'), findsNothing);
    // Free for another try.
    _server.fails.remove('PATCH event_registrations');
    await t.pump(const Duration(seconds: 5)); // the SnackBar goes
    await settleApp(t, 4);
    await t.tap(find.text('Check in'));
    await settleApp(t, 8);
    expect(checkInWrites(), 2, reason: 'the row was left busy');
    await end(t);
  });
}
