import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/presentation/event_ticket_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/owned_rows_postgrest.dart';
import '../support/pump_until.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// Mission 19 · core sweep MP-4 · Event ticket "Buy" replaced create-checkout's
// refusal with "Couldn't start checkout — try again…".
//
// create-checkout answers a ticket whose payment is still clearing (R5-F2),
// or one already bought, with 409 `already_subscribed` and its own words;
// PaymentService turns that into CheckoutRefused — "an answer, not a fault:
// 'try again' would never work, so the caller is told why". The event ticket
// screen's generic catch recorded it as a failure and said "Couldn't start
// checkout — try again in a moment…", which can never help. Every other
// caller (checkout_launcher, choose_package_screen) says the server's words;
// now this one does too, records nothing, and reads the registration again.
//
// MOCKED: as event_ticket_actions_are_their_owners_test (OwnedRowsPostgrest,
// member A signed in, a $20 event), with create-checkout answered here.
// HOW TO SEE IT FAIL: event_ticket_screen.dart from
// cplus-run/mission19/before_copies/mp4/.

const _regs = 'event_registrations';
const _processing = 'A payment for this ticket is still being processed. '
    'You will get it as soon as it clears.';

class _Server extends OwnedRowsPostgrest {
  (int, Object?)? checkout;
  int checkouts = 0;

  @override
  void reset() {
    super.reset();
    checkout = null;
    checkouts = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = checkout;
    if (request.url.path.endsWith('/functions/v1/create-checkout') &&
        answer != null) {
      checkouts++;
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(answer.$2))), answer.$1,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) =>
      settledFrames(t, server, step: const Duration(milliseconds: 20));

  Future<void> show(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2200);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        home: EventTicketScreen(event: {
      'id': 'e1',
      'title': 'Run Club',
      'is_free': false,
      'price': 20,
      'event_date': '2026-11-12T18:00:00+00:00',
    })));
    await settle(t);
    expect(find.text(r'Buy Ticket — $20'), findsOneWidget, reason: 'premise');
  }

  Future<void> buy(WidgetTester t) async {
    await t.tap(find.text(r'Buy Ticket — $20'));
    // A checkout is encoded in an isolate: only its arrival says it was sent.
    await pumpUntil(t, () => server.checkouts > 0, what: 'the checkout');
    await settle(t);
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  int registrationReads() => server.log
      .where((a) => a.table == _regs && a.method == 'GET' && a.who == memberA)
      .length;

  testWidgets(
      "a 'still processing' refusal says the server's words, records "
      'nothing, and reads the registration again', (t) async {
    server.checkout = (
      409,
      {
        'code': 'already_subscribed',
        'paymentProcessing': true,
        'error': _processing,
      }
    );
    await show(t);
    final readsBefore = registrationReads();
    await buy(t);
    expect(find.text(_processing), findsOneWidget,
        reason: "THE defect: the server's answer was replaced");
    expect(find.textContaining("Couldn't start checkout"), findsNothing,
        reason: 'THE defect: "try again" can never work here');
    expect(reported.map((f) => f.origin),
        isNot(contains('EventTicketScreen.buyTicket')),
        reason: 'THE defect: an answer was recorded as a fault');
    expect(registrationReads(), greaterThan(readsBefore),
        reason: 'the ticket may exist by now: read it again');
    await done(t);
  });

  testWidgets('control: a server fault still says it could not start',
      (t) async {
    server.checkout = (500, {'error': 'boom'});
    await show(t);
    await buy(t);
    expect(find.textContaining("Couldn't start checkout"), findsOneWidget);
    expect(
        reported.map((f) => f.origin), contains('EventTicketScreen.buyTicket'));
    await done(t);
  });
}
