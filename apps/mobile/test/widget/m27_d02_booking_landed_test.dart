import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/booking/presentation/booking_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_refusing_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #91 (cancel) and #92 (book): the member's
// Book a Call screen.
//
// A member books a slot, or cancels a booked call; while the write is out
// the screen that made it goes (A -> B -> A, or closed), and a new copy is
// opened. The new copy read the coach's slots and the member's calls BEFORE
// the write landed, and kept them until reopened: the old screen's `_load`
// sat behind `if (!mounted) return`. Now the old screen says the write
// landed (sayLanded) and the new one reads again (onLanded).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B2_d02_sites/before/.

/// The first read of every `_load`.
bool _reads(Sent s) => s.table == 'coach_client_relationships';

bool _call(Sent s) => s.table == 'coaching_calls';

String _soon(int hours) =>
    DateTime.now().toUtc().add(Duration(hours: hours)).toIso8601String();

void main() {
  final server = RefusingServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['coach_client_relationships'] = [
      for (final m in [memberA, memberB])
        {
          'coach_id': 'coach-1',
          'client_id': m,
          'status': 'active',
          'pending_at': null,
          'activated_at': '2026-01-01T00:00:00Z',
        }
    ];
    server.tables['public_profiles'] = [
      {'id': 'coach-1', 'first_name': 'Sam', 'last_name': 'Rivera'}
    ];
    server.tables['coach_availability'] = [
      {
        'id': 'slot-1',
        'coach_id': 'coach-1',
        'is_booked': false,
        'slot_time': _soon(48),
        'duration_minutes': 30,
        'type': 'check_in',
      }
    ];
    server.tables['coaching_calls'] = [
      for (final m in [memberA, memberB])
        {
          'id': 'call-$m',
          'client_id': m,
          'coach_id': 'coach-1',
          'status': 'scheduled',
          'scheduled_at': _soon(24),
          'duration_minutes': 30,
          'call_type': 'check_in',
        }
    ];
  });
  tearDown(resetFailureSink);

  final pages = {'booking': () => const BookingScreen()};

  Future<void> openBooking(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'booking');
    expect(find.text('Book'), findsOneWidget, reason: 'premise: the slot');
    expect(find.text('Cancel'), findsOneWidget, reason: 'premise: the call');
  }

  bool bookWrite(Sent s) => s.method == 'POST' && _call(s);
  Future<HeldWrite> startBook(WidgetTester t) async {
    await openBooking(t);
    final w = holdA(server, 'POST', 'coaching_calls');
    await t.tap(find.text('Book'));
    await pumpUntil(t, () => w.out, what: 'the booking is out');
    return w;
  }

  bool cancelWrite(Sent s) => s.method == 'PATCH' && _call(s);
  Future<HeldWrite> startCancel(WidgetTester t) async {
    await openBooking(t);
    await t.tap(find.text('Cancel'));
    await settleReal(t);
    final w = holdA(server, 'PATCH', 'coaching_calls');
    await t.tap(find.text('Cancel session'));
    await pumpUntil(t, () => w.out, what: 'the cancel is out');
    // The dialog's closing animation (fake time) ends before going on.
    await pumpUntil(t, () => find.byType(AlertDialog).evaluate().isEmpty,
        what: 'the dialog is gone', step: const Duration(milliseconds: 50));
    return w;
  }

  /// Once a booking lands the slot is no longer offered.
  void booked() => server.tables['coach_availability'] = [];

  /// Once a cancel lands A's call is no longer scheduled.
  void cancelled() => server.tables['coaching_calls']!
      .removeWhere((c) => c['client_id'] == memberA);

  final sites = {
    '#92 book': (startBook, bookWrite, booked, 'Book'),
    '#91 cancel': (startCancel, cancelWrite, cancelled, 'Cancel'),
  };

  for (final MapEntry(key: name, value: (start, write, landed, control))
      in sites.entries) {
    group(name, () {
      testWidgets(
          'THE defect: A -> B -> A while the write is out, a new screen '
          'opened: it lands and the new screen reads again once', (t) async {
        final w = await start(t);
        await switchAwayAndBack(t);
        await openPage(t, 'booking');
        expect(find.text(control), findsOneWidget,
            reason: 'premise: the new copy read before the write landed');
        final before = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        expect(find.text(control), findsNothing,
            reason: 'the new copy shows the calls and slots after the write');
        expect(server.readsBy(memberB, _reads), ofB, reason: 'nothing for B');
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while the write is out: read again once',
          (t) async {
        final w = await start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'booking');
        expect(find.text(control), findsOneWidget, reason: 'premise');
        final before = server.readsBy(memberA, _reads);
        landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        expect(find.text(control), findsNothing);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens the screen: B's copy "
          'reads nothing more, and nothing is read as A', (t) async {
        final w = await start(t);
        await switchTo(t, memberB);
        await openPage(t, 'booking');
        expect(landedListenerCount, 1, reason: "premise: B's copy listens");
        final ofA = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), ofA);
        expect(server.readsBy(memberB, _reads), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: read again once, by itself',
          (t) async {
        final w = await start(t);
        final before = server.readsBy(memberA, _reads);
        landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1,
            reason: 'its own re-read; no second one from the signal');
        expect(find.text(control), findsNothing);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a failed write after the screen closed reads nothing',
          (t) async {
        server.failing = write;
        final w = await start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'booking');
        final before = server.readsBy(memberA, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before,
            reason: 'the screen itself reads nothing after a failed write');
        expect(find.text(control), findsOneWidget);
        expect(reported, isNotEmpty, reason: 'the failure is recorded');
        await unmountLanded(t);
      });

      testWidgets(
          'REVIEW_B2 F1: the screen that made the write is still mounted '
          'under a newer copy: the newer copy reads again once and shows it',
          (t) async {
        final w = await start(t);
        await pushAgain(t, 'booking');
        expect(landedListenerCount, 2,
            reason: 'premise: both copies are mounted');
        expect(find.text(control), findsOneWidget,
            reason: 'premise: the newer copy read before the write landed');
        final before = server.readsBy(memberA, _reads);
        landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 2,
            reason: 'the sender reads again by itself, the newer copy once');
        expect(find.text(control), findsNothing,
            reason: 'the copy on screen shows the calls and slots after it');
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      '#92 a slot taken meanwhile (23505) after the screen closed: read '
      'again once, as the screen itself would', (t) async {
    server.refusing = bookWrite;
    final w = await startBook(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'booking');
    expect(find.text('Book'), findsOneWidget, reason: 'premise');
    final before = server.readsBy(memberA, _reads);
    booked(); // by somebody else
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(find.text('Book'), findsNothing, reason: 'the taken slot is gone');
    await unmountLanded(t);
  });

  testWidgets(
      '#91 a call already cancelled (0 rows) after the screen closed: read '
      'again once, as the screen itself would', (t) async {
    server.zeroRows = cancelWrite;
    final w = await startCancel(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'booking');
    expect(find.text('Cancel'), findsOneWidget, reason: 'premise');
    final before = server.readsBy(memberA, _reads);
    cancelled(); // already, elsewhere
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(find.text('Cancel'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets('one listener per open screen, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'booking');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
