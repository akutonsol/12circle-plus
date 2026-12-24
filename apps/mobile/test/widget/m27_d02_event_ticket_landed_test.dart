import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/presentation/event_ticket_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_refusing_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep row #111: the event ticket's free registration.
//
// A member registers; while the insert is out the screen that made it goes
// (A -> B -> A, or closed), and a new copy is opened. The new copy read "not
// registered" BEFORE the insert landed and kept offering Register until
// reopened: the old screen's ticket (its own answer) sat behind
// `if (!mounted) return`. Now the old screen says the registration landed
// (sayLanded) and the new one reads it (onLanded). One that lands while the
// new copy's read is still out is read once more after it.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B2_d02_sites/before/.

const _regs = 'event_registrations';
const _register = 'Register & Get Ticket';

bool _reads(Sent s) => s.table == _regs;
bool _insert(Sent s) => s.method == 'POST' && s.table == _regs;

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
    server.tables[_regs] = [];
  });
  tearDown(resetFailureSink);

  final pages = {
    'ticket': () => const EventTicketScreen(event: {
          'id': 'e1',
          'title': 'Run Club',
          'is_free': true,
          'event_date': '2026-12-20T18:00:00+00:00',
        }),
  };

  /// The insert landed: the server holds A's registration from now on.
  void landed() => server.tables[_regs] = [
        {
          'id': 'r-a',
          'event_id': 'e1',
          'user_id': memberA,
          'qr_code': 'TKT-LANDED',
          'status': 'confirmed',
        }
      ];

  Future<HeldWrite> startRegister(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'ticket');
    expect(find.text(_register), findsOneWidget, reason: 'premise');
    final w = holdA(server, 'POST', _regs);
    await t.tap(find.text(_register));
    await pumpUntil(t, () => w.out, what: 'the registration is out');
    return w;
  }

  testWidgets(
      'THE defect: A -> B -> A while the registration is out, a new ticket '
      'screen opened: it lands and the new screen reads it once', (t) async {
    final w = await startRegister(t);
    await switchAwayAndBack(t);
    await openPage(t, 'ticket');
    expect(find.text(_register), findsOneWidget,
        reason: 'premise: read before');
    final before = server.readsBy(memberA, _reads);
    final ofB = server.readsBy(memberB, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(server.readsBy(memberB, _reads), ofB, reason: 'nothing for B');
    expect(find.text('TKT-LANDED'), findsOneWidget,
        reason: 'the new screen shows the ticket that exists');
    expect(find.text(_register), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets('closed and reopened while it is out: read again once',
      (t) async {
    final w = await startRegister(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'ticket');
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(find.text('TKT-LANDED'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      'it lands while the new screen is still reading: read once more after '
      'that read (which may predate it)', (t) async {
    final w = await startRegister(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    final read = holdA(server, 'GET', _regs);
    await openPage(t, 'ticket');
    expect(read.out, isTrue, reason: "premise: the new screen's read is out");
    final before = server.readsBy(memberA, _reads);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before,
        reason: 'not while its own read is out');
    landed();
    await releaseLanded(t, read);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(find.text('TKT-LANDED'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while it is out, B opens the ticket: B's copy reads "
      'nothing more, and nothing is read as A', (t) async {
    final w = await startRegister(t);
    await switchTo(t, memberB);
    await openPage(t, 'ticket');
    expect(landedListenerCount, 1, reason: "premise: B's copy listens");
    final ofA = server.readsBy(memberA, _reads);
    final ofB = server.readsBy(memberB, _reads);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), ofA);
    expect(server.readsBy(memberB, _reads), ofB);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, the screen stays: it shows its ticket, no read',
      (t) async {
    final w = await startRegister(t);
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before,
        reason: 'the screen shows its own answer; no read from the signal');
    expect(find.text(_register), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      'control: a failed registration after the screen closed reads nothing',
      (t) async {
    server.failing = _insert;
    final w = await startRegister(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'ticket');
    final before = server.readsBy(memberA, _reads);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before,
        reason: 'nothing was registered, so nothing to read');
    expect(find.text(_register), findsOneWidget);
    expect(reported, isNotEmpty, reason: 'the failure is recorded');
    await unmountLanded(t);
  });

  testWidgets(
      '"already registered" (23505) after the screen closed: read again '
      'once, as the screen itself would', (t) async {
    server.refusing = _insert;
    final w = await startRegister(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'ticket');
    final before = server.readsBy(memberA, _reads);
    landed(); // the registration that was already there (another device)
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    expect(find.text('TKT-LANDED'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      'REVIEW_B2 F1: the screen that registered is still mounted under a '
      'newer copy: the newer copy reads it once and shows the ticket',
      (t) async {
    final w = await startRegister(t);
    await pushAgain(t, 'ticket');
    expect(landedListenerCount, 2, reason: 'premise: both copies are mounted');
    expect(find.text(_register), findsOneWidget,
        reason: 'premise: the newer copy read before it landed');
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'the sender shows its own answer; the newer copy reads once');
    expect(find.text('TKT-LANDED'), findsOneWidget);
    expect(find.text(_register), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  /// Holds the next [method] on [_regs] sent by A from now on, and only it.
  HeldWrite holdOne(String method) {
    final mark = server.log.length;
    bool same(Sent s) =>
        s.method == method && s.table == _regs && s.who == memberA;
    return holdA(server, method, _regs,
        where: (s) =>
            identical(s, server.log.skip(mark).where(same).firstOrNull));
  }

  Finder couldnt() =>
      find.textContaining("Couldn't complete your registration");

  testWidgets(
      'REVIEW_B2 F3: "already registered" (23505) is answered while the read '
      "another copy's registration started is still out: that read is waited "
      'for, and no failure is said over the ticket', (t) async {
    await mountLanded(t, pages);
    await openPage(t, 'ticket');
    final x = holdOne('POST');
    await t.tap(find.text(_register));
    await pumpUntil(t, () => x.out, what: "X's registration is out");
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: copy X is gone');
    await openPage(t, 'ticket');
    expect(find.text(_register), findsOneWidget, reason: 'premise: Y read');
    final y = holdOne('POST');
    await t.tap(find.text(_register));
    await pumpUntil(t, () => y.out, what: "Y's registration is out");
    final check = holdOne('GET');
    landed();
    await releaseLanded(t, x);
    expect(check.out, isTrue,
        reason: "premise: Y's read, started by X's registration, is out");
    server.refusing = _insert;
    await releaseLanded(t, y);
    expect(couldnt(), findsNothing,
        reason: 'nothing is said while the registration is being read');
    await releaseLanded(t, check);
    expect(find.text('TKT-LANDED'), findsOneWidget, reason: 'the ticket');
    expect(couldnt(), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'REVIEW_B2 F3: "already registered" (23505) while a read is out that '
      'began before that registration existed (another event\'s registration '
      'started it): it is read once more, and the ticket is shown', (t) async {
    // Two events; the signal says only "a registration of A's landed".
    await mountLanded(t, {
      ...pages,
      'ticket2': () => const EventTicketScreen(event: {
            'id': 'e2',
            'title': 'Swim Club',
            'is_free': true,
            'event_date': '2026-12-21T18:00:00+00:00',
          }),
    });
    await openPage(t, 'ticket2');
    final x = holdOne('POST'); // X registers for e2
    await t.tap(find.text(_register));
    await pumpUntil(t, () => x.out, what: "X's registration is out");
    await pushAgain(t, 'ticket'); // Y: e1, over X
    expect(landedListenerCount, 2, reason: 'premise: both are mounted');
    expect(find.text(_register), findsOneWidget, reason: 'premise: Y read');
    final y = holdOne('POST');
    await t.tap(find.text(_register));
    await pumpUntil(t, () => y.out, what: "Y's registration is out");
    final check = holdOne('GET');
    await releaseLanded(t, x); // (the fake's GET does not filter by event)
    expect(check.out, isTrue,
        reason: "premise: Y's read, started by X's registration, is out");
    // Y's event was registered meanwhile (another device), after that read
    // arrived: Y's insert is answered 23505.
    server.tables[_regs] = [
      {
        'id': 'r-other',
        'event_id': 'e1',
        'user_id': memberA,
        'qr_code': 'TKT-OTHER',
        'status': 'confirmed',
      }
    ];
    server.refusing = _insert;
    await releaseLanded(t, y);
    await releaseLanded(t, check); // "not registered": from before
    expect(find.text('TKT-OTHER'), findsOneWidget,
        reason: 'read once more after the 23505: the ticket that exists');
    expect(couldnt(), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets('one listener per open screen, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'ticket');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
