import 'dart:async';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_availability_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #119 (delete a slot), #120 (cancel a
// session), #122 (the Reopen slot retry; #121 is the write both #120 and #122
// send) and #124 (publish a slot from the sheet): the coach's Manage
// Availability page.
//
// A coach changes a slot or a session; while the write is out the page that
// made it goes (A -> B -> A, or closed), and a new copy is opened. The new
// copy read the slots and sessions BEFORE the write landed and kept them
// until reopened: the old page's `_load` sat behind `mounted` checks (and the
// sheet's `onSaved` behind its own). Now the page (or the sheet) that made
// the write says it landed (sayLanded) and every other copy reads again
// (onLanded). A sheet closed while its slot is on its way tells the page
// under it too.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B2_d02_sites/before/.

/// The first read of every `_load`.
bool _reads(Sent s) => s.table == 'coach_availability';

String _soon(int hours) =>
    DateTime.now().toUtc().add(Duration(hours: hours)).toIso8601String();

typedef _Site = ({
  Future<HeldWrite> Function(WidgetTester) start,
  bool Function(Sent) write,
  Future<void> Function(WidgetTester) close,
  void Function() landed,
  String before,
  String after,
  int ownReads,
  int refusedReads,
  bool deadMessenger,
});

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  /// Errors thrown by the page's own code after the tap that started it
  /// (its async follow-up runs in the zone of that tap). Each test leaves
  /// none, except the one pre-existing error named where it is expected.
  final thrown = <Object>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> slot(String id, String coach, int mins, bool booked) => {
        'id': id,
        'coach_id': coach,
        'slot_time': _soon(24 + mins),
        'duration_minutes': mins,
        'type': 'check_in',
        'is_booked': booked,
      };

  setUp(() {
    server.reset();
    thrown.clear();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['coach_availability'] = [
      slot('slot-1', memberA, 30, false),
      slot('slot-2', memberA, 45, true),
      slot('slot-b', memberB, 30, false),
    ];
    server.tables['coaching_calls'] = [
      {
        'id': 'call-1',
        'coach_id': memberA,
        'client_id': 'client-1',
        'status': 'scheduled',
        'scheduled_at': _soon(69),
        'duration_minutes': 45,
        'call_type': 'check_in',
        'availability_slot_id': 'slot-2',
        'client': {'first_name': 'Jo', 'last_name': 'Client'},
      }
    ];
  });
  tearDown(() {
    resetFailureSink();
    expect(thrown, isEmpty, reason: 'nothing thrown by the page');
  });

  final pages = {'slots': () => const CoachAvailabilityScreen()};

  Future<void> openSlots(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'slots');
    expect(find.text('30 min • Available'), findsOneWidget, reason: 'premise');
    expect(find.text('45 min • Booked'), findsOneWidget, reason: 'premise');
  }

  Future<void> dialogGone(WidgetTester t) =>
      pumpUntil(t, () => find.byType(AlertDialog).evaluate().isEmpty,
          what: 'the dialog is gone', step: const Duration(milliseconds: 50));

  /// [method] on [table] by A, sent from now on (not one already in the log).
  HeldWrite holdNext(String method, String table) {
    final mark = server.log.length;
    return holdA(server, method, table,
        where: (s) => server.log.indexOf(s) >= mark);
  }

  /// A tap whose handler's async follow-up reports errors into [thrown].
  Future<void> tapCaught(WidgetTester t, Finder f) async {
    await runZonedGuarded<Future<void>>(
        () => t.tap(f), (e, _) => thrown.add(e));
  }

  Future<void> cancelSession(WidgetTester t) async {
    await tapCaught(t, find.text('Cancel'));
    await settleReal(t);
    await t.tap(find.text('Cancel session'));
  }

  void callGone() => server.tables['coaching_calls'] = [];
  void slot2Open() => server.tables['coach_availability']![1] =
      slot('slot-2', memberA, 45, false);

  final sites = <String, _Site>{
    '#119 delete a slot': (
      start: (t) async {
        await openSlots(t);
        final w = holdNext('DELETE', 'coach_availability');
        await t.tap(find.byWidgetPredicate(
            (w) => w is IconButton && (w.tooltip ?? '').startsWith('Delete ')));
        await pumpUntil(t, () => w.out, what: 'the delete is out');
        return w;
      },
      write: (s) => s.method == 'DELETE' && s.table == 'coach_availability',
      close: closePage,
      landed: () => server.tables['coach_availability']!
          .removeWhere((s) => s['id'] == 'slot-1'),
      before: '30 min • Available',
      after: '',
      ownReads: 1,
      refusedReads: 0,
      deadMessenger: false,
    ),
    '#120 cancel a session': (
      start: (t) async {
        await openSlots(t);
        final w = holdNext('PATCH', 'coaching_calls');
        await cancelSession(t);
        await pumpUntil(t, () => w.out, what: 'the cancel is out');
        await dialogGone(t);
        return w;
      },
      write: (s) => s.method == 'PATCH' && s.table == 'coaching_calls',
      close: closePage,
      landed: () {
        callGone();
        slot2Open();
      },
      before: '45 min • Booked',
      after: '45 min • Available',
      ownReads: 1,
      refusedReads: 0,
      deadMessenger: true,
    ),
    '#122 Reopen slot': (
      start: (t) async {
        await openSlots(t);
        // The cancel lands and its slot does not reopen (0 rows).
        server.zeroRows =
            (s) => s.method == 'PATCH' && s.table == 'coach_availability';
        await cancelSession(t);
        await pumpUntil(t, () => find.text('Reopen slot').evaluate().isNotEmpty,
            what: 'the Reopen slot retry is offered',
            step: const Duration(milliseconds: 50));
        await dialogGone(t);
        server.zeroRows = (_) => false;
        callGone();
        await settleReal(t);
        final w = holdNext('PATCH', 'coach_availability');
        await tapCaught(t, find.text('Reopen slot'));
        await pumpUntil(t, () => w.out, what: 'the reopen is out');
        return w;
      },
      write: (s) => s.method == 'PATCH' && s.table == 'coach_availability',
      close: closePage,
      landed: slot2Open,
      before: '45 min • Booked',
      after: '45 min • Available',
      // The page reads again after the retry whatever its answer.
      ownReads: 1,
      refusedReads: 1,
      deadMessenger: true,
    ),
    '#124 publish a slot': (
      start: (t) async {
        await openSlots(t);
        await t.tap(find.text('Add Slot'));
        await settleReal(t);
        await t.pump(const Duration(milliseconds: 400)); // the sheet opens
        final w = holdNext('POST', 'coach_availability');
        await t.tap(find.text('Publish Slot'));
        await pumpUntil(t, () => w.out, what: 'the slot is out');
        expect(find.text('Add Availability Slot'), findsOneWidget,
            reason: 'premise: the sheet is up while its slot is out');
        return w;
      },
      write: (s) => s.method == 'POST' && s.table == 'coach_availability',
      close: (t) async {
        await t.tap(find.byIcon(Icons.close));
        await pumpUntil(
            t, () => find.text('Add Availability Slot').evaluate().isEmpty,
            what: 'the sheet is gone', step: const Duration(milliseconds: 50));
        await closePage(t);
      },
      landed: () => server.tables['coach_availability']!
          .add(slot('slot-3', memberA, 60, false)),
      before: '',
      after: '60 min • Available',
      ownReads: 1,
      refusedReads: 0,
      deadMessenger: false,
    ),
  };

  void showsBefore(_Site site) {
    if (site.before.isNotEmpty) expect(find.text(site.before), findsOneWidget);
    if (site.after.isNotEmpty) expect(find.text(site.after), findsNothing);
  }

  void showsLanded(_Site site) {
    if (site.before.isNotEmpty) {
      expect(find.text(site.before), findsNothing,
          reason: 'what was there before the write is gone');
    }
    if (site.after.isNotEmpty) {
      expect(find.text(site.after), findsOneWidget,
          reason: 'what the write made is shown');
    }
  }

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      testWidgets(
          'THE defect: A -> B -> A while the write is out, a new page '
          'opened: it lands and the new page reads again once', (t) async {
        final w = await site.start(t);
        await switchAwayAndBack(t);
        await openPage(t, 'slots');
        showsBefore(site);
        final before = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        showsLanded(site);
        expect(server.readsBy(memberB, _reads), ofB, reason: 'nothing for B');
        // REVIEW_B2 F5: after A -> B -> A the old page's "Session
        // cancelled" / "Slot reopened" would go on the ScaffoldMessenger it
        // captured, which belongs to the generation that was unmounted;
        // showing it there threw. Nothing is shown there now, and nothing
        // thrown (tearDown checks [thrown] for every test).
        expect(t.takeException(), isNull);
        if (site.deadMessenger) {
          expect(thrown, isEmpty,
              reason: "nothing is shown on the gone generation's messenger");
        }
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while the write is out: read again once',
          (t) async {
        final w = await site.start(t);
        await site.close(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'slots');
        showsBefore(site);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        showsLanded(site);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens the page: B's copy reads "
          'nothing more, and nothing is read as A', (t) async {
        final w = await site.start(t);
        await switchTo(t, memberB);
        await openPage(t, 'slots');
        expect(landedListenerCount, 1, reason: "premise: B's copy listens");
        final ofA = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), ofA);
        expect(server.readsBy(memberB, _reads), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the page stays: read again once, by itself',
          (t) async {
        final w = await site.start(t);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + site.ownReads,
            reason: 'its own re-read; no second one from the signal');
        showsLanded(site);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a failed write after the page closed: read again only '
          'where the page itself would have', (t) async {
        server.failing = site.write;
        final w = await site.start(t);
        await site.close(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'slots');
        final before = server.readsBy(memberA, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + site.refusedReads);
        showsBefore(site);
        expect(reported, isNotEmpty, reason: 'the failure is recorded');
        await unmountLanded(t);
      });

      testWidgets(
          'REVIEW_B2 F1: the page (or sheet) that made the write is still '
          'mounted under a newer copy: the newer copy reads again once and '
          'shows it', (t) async {
        final w = await site.start(t);
        await pushAgain(t, 'slots');
        expect(landedListenerCount, 2,
            reason: 'premise: both copies are mounted');
        showsBefore(site);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + site.ownReads + 1,
            reason: "the sender's own read again, and the newer copy once");
        showsLanded(site);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      '#124 the sheet closed while its slot is out, the page stays: the page '
      'reads again once', (t) async {
    final site = sites['#124 publish a slot']!;
    final w = await site.start(t);
    await t.tap(find.byIcon(Icons.close));
    await pumpUntil(
        t, () => find.text('Add Availability Slot').evaluate().isEmpty,
        what: 'the sheet is gone', step: const Duration(milliseconds: 50));
    expect(landedListenerCount, 1, reason: 'premise: the page is open');
    final before = server.readsBy(memberA, _reads);
    site.landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    showsLanded(site);
    await unmountLanded(t);
  });

  testWidgets(
      '#120 a session already cancelled (0 rows) after the page closed: read '
      'again once, as the page itself would', (t) async {
    final site = sites['#120 cancel a session']!;
    server.zeroRows = site.write;
    final w = await site.start(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'slots');
    expect(find.text('UPCOMING SESSIONS'), findsOneWidget, reason: 'premise');
    final before = server.readsBy(memberA, _reads);
    callGone(); // cancelled already, elsewhere
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(find.text('UPCOMING SESSIONS'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      'REVIEW_B2 F5: a cancel lands after A -> B -> A and its slot does not '
      "reopen: the Reopen slot notice is not shown on the gone generation's "
      'messenger, and nothing is thrown', (t) async {
    final site = sites['#120 cancel a session']!;
    final w = await site.start(t);
    server.zeroRows =
        (s) => s.method == 'PATCH' && s.table == 'coach_availability';
    await switchAwayAndBack(t);
    await openPage(t, 'slots');
    final before = server.readsBy(memberA, _reads);
    callGone();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'D-02: the new page reads again');
    expect(thrown, isEmpty,
        reason: "nothing is shown on the gone generation's messenger");
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F9 (#120): the client's notification is still out: the "
      'other copies have read again already, and read only once', (t) async {
    final site = sites['#120 cancel a session']!;
    final w = await site.start(t);
    final note = holdNext('POST', 'notifications');
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'slots');
    showsBefore(site);
    final before = server.readsBy(memberA, _reads);
    site.landed();
    await releaseLanded(t, w);
    expect(note.out, isTrue, reason: 'premise: the notification is out');
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'once the cancel and its slot have answered');
    showsLanded(site);
    await releaseLanded(t, note);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'and not again after the notification');
    await unmountLanded(t);
  });

  testWidgets('one listener per open page, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'slots');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
