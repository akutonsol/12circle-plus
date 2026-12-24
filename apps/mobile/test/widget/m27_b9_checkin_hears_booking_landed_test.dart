import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/booking/presentation/booking_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_refusing_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B9 · item 2 (REVIEW_CROSS_CUTTING XC-F1): the check-in
// screen's "Upcoming Sessions" are the member's `coaching_calls`, the rows
// the Book a Call screen books (and cancels). The booking screen says when
// its write lands (`sayLanded(LandedData.booking, ...)`), but only booking
// screens listened: a check-in screen opened while a booking was out (the
// booking screen closed, or A -> B -> A) kept the calls it read before the
// booking landed ("No upcoming sessions") until it was opened again. Now it
// listens (onLanded, the D-02 rule: same account, while it is signed in)
// and reads its calls again once.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope),
// as m27_d02_booking_landed_test.dart.
// HOW TO SEE IT FAIL: checkin_screen.dart from
// cplus-run/mission27/implementations/B9_final_df_fixes/before/.

/// The check-in screen's read of the member's upcoming calls (`_loadCalls`).
bool _calls(Sent s) =>
    s.table == 'coaching_calls' && s.query.contains('coach:coach_id');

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
    // Nobody has a call yet: the check-in screen says so.
    server.tables['coaching_calls'] = [];
  });
  tearDown(resetFailureSink);

  final pages = {
    'booking': () => const BookingScreen(),
    'checkins': () => const CheckinScreen(),
  };

  /// A books the slot; the insert is held.
  Future<HeldWrite> startBook(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'booking');
    expect(find.text('Book'), findsOneWidget, reason: 'premise: the slot');
    final w = holdA(server, 'POST', 'coaching_calls');
    await t.tap(find.text('Book'));
    await pumpUntil(t, () => w.out, what: 'the booking is out');
    return w;
  }

  /// Once the booking lands, A has the call (and the slot is taken).
  void booked() {
    server.tables['coach_availability'] = [];
    server.tables['coaching_calls'] = [
      {
        'id': 'call-a',
        'client_id': memberA,
        'coach_id': 'coach-1',
        'status': 'scheduled',
        'scheduled_at': _soon(48),
        'duration_minutes': 30,
        'call_type': 'check_in',
        'coach': {'first_name': 'Sam', 'last_name': 'Rivera'},
      }
    ];
  }

  Future<void> openCheckins(WidgetTester t) async {
    await openPage(t, 'checkins');
    await t.pump(const Duration(seconds: 1));
    expect(
        find.text('No upcoming sessions', skipOffstage: false), findsOneWidget,
        reason: 'premise: the check-in screen read before the booking landed');
  }

  testWidgets(
      'THE defect: the booking screen closed while the booking is out, '
      'check-in opened: it lands and check-in reads its calls again once',
      (t) async {
    final w = await startBook(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the booking screen gone');
    await openCheckins(t);
    final before = server.readsBy(memberA, _calls);
    booked();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _calls), before + 1,
        reason: 'THE defect (XC-F1): the booking landed and check-in kept the '
            'calls it read before it');
    expect(find.text('No upcoming sessions', skipOffstage: false), findsNothing,
        reason: 'check-in shows the booked session');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect: A -> B -> A while the booking is out, check-in opened: it '
      'lands and check-in reads its calls again once, nothing as B', (t) async {
    final w = await startBook(t);
    await switchAwayAndBack(t);
    await openCheckins(t);
    final before = server.readsBy(memberA, _calls);
    final ofB = server.readsBy(memberB, _calls);
    booked();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _calls), before + 1,
        reason: 'THE defect (XC-F1)');
    expect(
        find.text('No upcoming sessions', skipOffstage: false), findsNothing);
    expect(server.readsBy(memberB, _calls), ofB, reason: 'nothing for B');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while A's booking is out, B opens check-in: B's "
      'check-in reads nothing more, and nothing is read as A', (t) async {
    final w = await startBook(t);
    await switchTo(t, memberB);
    await openPage(t, 'checkins');
    await t.pump(const Duration(seconds: 1));
    expect(landedListenerCount, 1, reason: "premise: B's check-in listens");
    final ofA = server.readsBy(memberA, _calls);
    final ofB = server.readsBy(memberB, _calls);
    booked();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _calls), ofA);
    expect(server.readsBy(memberB, _calls), ofB,
        reason: "A's booking is not B's to read");
    await unmountLanded(t);
  });

  testWidgets(
      'control: a failed booking after the booking screen closed: check-in '
      'reads nothing more', (t) async {
    server.failing = (s) => s.method == 'POST' && s.table == 'coaching_calls';
    final w = await startBook(t);
    await closePage(t);
    await openCheckins(t);
    final before = server.readsBy(memberA, _calls);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _calls), before,
        reason: 'nothing landed: nothing is said');
    expect(reported, isNotEmpty, reason: 'the failure is recorded');
    await unmountLanded(t);
  });

  /// Back to BASE in the same generation: the check-in screen has no back
  /// button of its own (AppScaffold), so its route is popped.
  Future<void> closeCheckins(WidgetTester t) async {
    GoRouter.of(t.element(find.byType(CheckinScreen))).pop();
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('BASE'), findsOneWidget, reason: 'premise: closed');
  }

  testWidgets('one listener per open check-in screen, none after it closes',
      (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'checkins');
    expect(landedListenerCount, 1);
    await closeCheckins(t);
    expect(landedListenerCount, 0,
        reason: 'the check-in screen cancelled its listener');
    await unmountLanded(t);
  });
}
