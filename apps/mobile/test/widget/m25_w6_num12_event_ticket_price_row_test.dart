import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/presentation/event_ticket_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · NUM-12 (REVIEW_I4_NUMERIC §1), the decision-free part:
// the event ticket's price row. `events.price` is numeric, and PostgREST sends
// NaN and ±Infinity as the strings "NaN", "Infinity", "-Infinity"; the row's
// `price is num ? dollarText(price) : '\$${event['price']}'` drew "$NaN" or
// "$Infinity". The row is now read as a finite number (finiteNumberOrNull,
// recorded with the event's id) and is not drawn when there is none, as it
// already is not drawn for no price or a price of 0.
//
// NOT changed (OWNER, NUM-12): what the paid event card (events_screen.dart)
// and the "Buy Ticket — …" button say with no readable price (new text). The
// button's text is pinned below as today's, owner-pending.
//
// Harness: event_ticket_status_is_said_test's (the real screen, A signed in,
// support/owned_rows_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: event_ticket_screen.dart from
// cplus-run/mission25/impl/W6/before/ (logs/NUM-12_before.log).

void main() {
  final server = OwnedRowsPostgrest();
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

  Finder priceRow() => find.ancestor(
      of: find.byIcon(Icons.attach_money_rounded), matching: find.byType(Row));

  Future<void> show(WidgetTester t, Object? price, {bool free = false}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2200);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        home: EventTicketScreen(event: {
      'id': 'e1',
      'title': 'Run Club',
      'is_free': free,
      'price': price,
      'event_date': '2026-11-12T18:00:00+00:00',
    })));
    await settledFrames(t, server, step: const Duration(milliseconds: 20));
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  for (final bad in ['NaN', 'Infinity', '-Infinity']) {
    testWidgets(
        'THE defect: price "$bad" — no "\$$bad" price row; recorded with the '
        "event's id", (t) async {
      await show(t, bad);
      expect(find.text('\$$bad'), findsNothing,
          reason: 'NUM-12: the price row drew the raw string');
      expect(priceRow(), findsNothing,
          reason: 'no readable price: the row is not drawn');
      expect(reported.map((f) => '${f.error}'),
          everyElement(contains('events.price e1')));
      expect(reported, isNotEmpty);
      // OWNER-pending (NUM-12, not changed): the button's text.
      expect(find.text('Buy Ticket — \$$bad'), findsOneWidget);
      await done(t);
    });
  }

  testWidgets('control: a price of 20 is "\$20" in the row, as before',
      (t) async {
    await show(t, 20);
    expect(find.descendant(of: priceRow(), matching: find.text('\$20')),
        findsOneWidget);
    expect(find.text('Buy Ticket — \$20'), findsOneWidget);
    expect(reported, isEmpty);
    await done(t);
  });

  testWidgets('control: 12.5 is "\$12.50"; no price and 0 draw no row',
      (t) async {
    await show(t, 12.5);
    expect(find.descendant(of: priceRow(), matching: find.text('\$12.50')),
        findsOneWidget);
    await done(t);
    await show(t, null, free: true);
    expect(priceRow(), findsNothing);
    await done(t);
    await show(t, 0, free: true);
    expect(priceRow(), findsNothing);
    expect(reported, isEmpty);
    await done(t);
  });
}
