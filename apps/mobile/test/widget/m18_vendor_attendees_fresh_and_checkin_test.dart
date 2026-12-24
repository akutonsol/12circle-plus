import 'dart:async';

import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// M18 · vendor/marketplace sweep VM-1 and VM-8 (the vendor's attendee list).
//
// VM-1. `eventRegistrationsProvider` was kept for the app session and the
// list had no refresh: someone who registered after the vendor first opened
// the event was missing at the door, and could not be checked in, until a
// check-in elsewhere or an app restart. Its sibling `eventSessionsProvider`
// is dropped with its screen for this reason. The list is now read on each
// opening, and can be pulled to refresh.
//
// VM-8. The check-in toggle was a bare GestureDetector — no button role, no
// checked state — and nothing stopped a second tap while the write was on
// the wire: on a slow connection a second PATCH re-stamped `checked_in_at`.
// (M18 BK-7 fixed the same class on the Action Center's done circle.)
//
// HOW TO SEE IT FAIL: restore lib/features/vendor/ from
// cplus-run/mission18/before_copies/vm1_vm8/.

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Map<String, Object?> _reg(String id, String user, {String? checkedIn}) => {
      'id': id,
      'event_id': 'ev-a',
      'user_id': user,
      'status': 'registered',
      'checked_in_at': checkedIn,
      'registered_at': '2026-11-20T10:00:00Z',
      'paid': false,
    };

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, _store);
    Supabase.instance.client.auth.onAuthStateChange
        .listen((_) {}, onError: (Object _) {});
  });

  int regReads() => _server.sent
      .where((s) => s.method == 'GET' && s.name == 'event_registrations')
      .length;
  int checkInWrites() => _server.sent
      .where((s) => s.method == 'PATCH' && s.name == 'event_registrations')
      .length;

  Future<void> openPortal(WidgetTester t) async {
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
    _server.rows['event_registrations:$acctA'] = [_reg('r1', 'att-1')];
    _server.rows['event_attendee_profiles:$acctA'] = [
      {
        'id': 'att-1',
        'first_name': 'Ada',
        'last_name': 'Early',
        'email': 'ada@x.test'
      },
      {
        'id': 'att-2',
        'first_name': 'Bo',
        'last_name': 'Late',
        'email': 'bo@x.test'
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
  }

  Future<void> openAttendees(WidgetTester t) async {
    await t.tap(find.text('Saturday Bootcamp'));
    await settleApp(t, 6);
    expect(find.text('Ada Early'), findsOneWidget,
        reason: 'premise: the list is open');
  }

  Future<void> back(WidgetTester t) async {
    await t.pageBack();
    await settleApp(t, 16);
    expect(find.text('Ada Early'), findsNothing,
        reason: 'premise: back on the portal');
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  group('VM-1 · the attendee list is read on each opening', () {
    testWidgets('someone who registered since is listed on the next opening',
        (t) async {
      await openPortal(t);
      await openAttendees(t);
      expect(regReads(), 1);
      await back(t);

      _server.rows['event_registrations:$acctA']!.add(_reg('r2', 'att-2'));
      await openAttendees(t);
      expect(regReads(), 2,
          reason: 'THE defect: the cached list is drawn, nothing read');
      expect(find.text('Bo Late'), findsOneWidget,
          reason: 'THE defect: the late registrant is missing at the door');
      await end(t);
    });

    testWidgets('a pull refreshes the open list', (t) async {
      await openPortal(t);
      await openAttendees(t);
      _server.rows['event_registrations:$acctA']!.add(_reg('r2', 'att-2'));
      final before = regReads();
      // Past RefreshIndicator's trigger (a quarter of the list's height).
      await t.fling(find.text('Ada Early'), const Offset(0, 1200), 1000);
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 300));
      }
      await settleApp(t, 10);
      expect(regReads(), before + 1, reason: 'the pull reads again');
      expect(find.text('Bo Late'), findsOneWidget,
          reason: 'THE defect: the list had no refresh');
      await end(t);
    });
  });

  group('VM-8 · the check-in toggle', () {
    testWidgets('a second tap while the write is on the wire sends nothing',
        (t) async {
      await openPortal(t);
      await openAttendees(t);
      final hold =
          _server.holds['PATCH event_registrations:$acctA'] = Completer<void>();
      await t.tap(find.text('Check in'));
      await settleApp(t, 3);
      expect(checkInWrites(), 1, reason: 'premise: the write is on the wire');
      await t.tap(find.text('Check in'), warnIfMissed: false);
      await settleApp(t, 3);
      expect(checkInWrites(), 1,
          reason: 'THE defect: a second PATCH re-stamps the time');
      hold.complete();
      await settleApp(t, 8);
      expect(checkInWrites(), 1);
      await end(t);
    });

    testWidgets(
        'review S11-2: a second tap before the list is read back sends nothing',
        (t) async {
      // The write has answered, but the re-read of the list has not: the row
      // still reads "Check in". It stays busy until the stored state is back,
      // so a second tap does not re-stamp the time.
      await openPortal(t);
      await openAttendees(t);
      final reread =
          _server.holds['GET event_registrations:$acctA'] = Completer<void>();
      await t.tap(find.text('Check in'));
      await settleApp(t, 3);
      expect(checkInWrites(), 1, reason: 'premise: the write was sent');
      expect(find.text('Check in'), findsOneWidget,
          reason: 'premise: the re-read is held, the row is not redrawn');
      await t.tap(find.text('Check in'), warnIfMissed: false);
      await settleApp(t, 3);
      expect(checkInWrites(), 1,
          reason: 'S11-2: the toggle came free before the list was read back');
      reread.complete();
      await settleApp(t, 8);
      expect(checkInWrites(), 1);
      await end(t);
    });

    testWidgets(
        'it is a named button with a checked state, and works by semantics',
        (t) async {
      await openPortal(t);
      await openAttendees(t);
      final node = t.getSemantics(find.text('Check in'));
      expect(node.getSemanticsData().label, contains('Ada Early'));
      expect(node,
          isSemantics(isButton: true, hasCheckedState: true, isChecked: false));
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await settleApp(t, 8);
      expect(checkInWrites(), 1, reason: 'the semantics tap checks in');
      await end(t);
    });

    testWidgets('control: a checked-in attendee reads checked', (t) async {
      await openPortal(t);
      _server.rows['event_registrations:$acctA'] = [
        _reg('r1', 'att-1', checkedIn: '2026-12-05T09:05:00Z')
      ];
      await openAttendees(t);
      final node = t.getSemantics(find.text('In'));
      expect(node,
          isSemantics(isButton: true, hasCheckedState: true, isChecked: true));
      await end(t);
    });
  });
}
