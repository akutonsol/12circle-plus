import 'package:circle_fitness/features/classes/domain/whats_on_provider.dart';
import 'package:circle_fitness/features/classes/presentation/event_ticket_screen.dart';
import 'package:circle_fitness/features/classes/presentation/events_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// M18 · vendor/marketplace sweep VM-3 and VM-6 (the member's side).
//
// VM-3. A vendor's price goes out as a Dart double (`parsePriceInput`), and
// numeric keeps its scale: it comes back 20.0 / 12.5. The Events card, the
// ticket's price row and its "Buy Ticket" button printed it raw — "$20.0",
// "$12.5" — where MNY-2's `dollarText` (the vendor's own card) says "$20" /
// "$12.50".
//
// VM-6. A blank location was saved as '' (fixed at the writer too), and the
// readers drew a pin with no place beside it for '' — they tested only null.
// Rows already stored as '' are read as no location.
//
// HOW TO SEE IT FAIL: restore lib/features/classes/presentation/ from
// cplus-run/mission18/before_copies/vm3_vm6/.

Map<String, dynamic> _event(
        {Object? price, bool free = false, Object? location}) =>
    {
      'id': 'e1',
      'title': 'Run Club',
      'description': 'Easy 5k.',
      'is_free': free,
      'price': price,
      'location': location,
      'event_date':
          DateTime.now().add(const Duration(days: 3)).toUtc().toIso8601String(),
      'max_capacity': 20,
    };

void main() {
  final server = OwnedRowsPostgrest();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  Future<void> settle(WidgetTester t) =>
      settledFrames(t, server, step: const Duration(milliseconds: 20));

  Future<void> ticket(WidgetTester t, Map<String, dynamic> event) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2200);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(home: EventTicketScreen(event: event)));
    await settle(t);
  }

  Future<void> events(WidgetTester t, Map<String, dynamic> event) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2200);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(overrides: [
      whatsOnEventsProvider.overrideWith((ref) async => [event])
    ], child: const MaterialApp(home: EventsScreen())));
    await settle(t);
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  group('VM-3 · a stored price reads as money', () {
    for (final (stored, shown) in [(20.0, r'$20'), (12.5, r'$12.50')]) {
      testWidgets('ticket: $stored is "$shown" on the button and the price row',
          (t) async {
        await ticket(t, _event(price: stored));
        expect(find.text('Buy Ticket — $shown'), findsOneWidget,
            reason: 'THE defect: "Buy Ticket — \$$stored"');
        expect(find.text(shown), findsOneWidget, reason: 'the price row');
        expect(find.text('\$$stored'), findsNothing);
        await done(t);
      });

      testWidgets('Events card: $stored is "$shown"', (t) async {
        await events(t, _event(price: stored));
        expect(find.text(shown), findsOneWidget,
            reason: 'THE defect: "\$$stored" on the card');
        await done(t);
      });
    }

    testWidgets('control: an int price and a free event read as before',
        (t) async {
      await ticket(t, _event(price: 20));
      expect(find.text(r'Buy Ticket — $20'), findsOneWidget);
      await done(t);
      await events(t, _event(price: 0, free: true));
      expect(find.text('FREE'), findsOneWidget);
      await done(t);
    });
  });

  group("VM-6 · a blank location is no location", () {
    for (final blank in ['', '   ']) {
      testWidgets(
          'ticket: location ${blank.isEmpty ? "''" : 'spaces'} draws no pin',
          (t) async {
        await ticket(t, _event(price: 20, location: blank));
        expect(find.byIcon(Icons.location_on_rounded), findsNothing,
            reason: 'THE defect: a pin with no place');
        await done(t);
      });

      testWidgets(
          'Events card: location ${blank.isEmpty ? "''" : 'spaces'} draws no pin',
          (t) async {
        await events(t, _event(price: 20, location: blank));
        expect(find.byIcon(Icons.location_on_outlined), findsNothing,
            reason: 'THE defect: a pin with no place');
        await done(t);
      });
    }

    testWidgets('control: a real location is drawn on both', (t) async {
      await ticket(t, _event(price: 20, location: 'Hope Gardens'));
      expect(find.byIcon(Icons.location_on_rounded), findsOneWidget);
      expect(find.text('Hope Gardens'), findsOneWidget);
      await done(t);
      await events(t, _event(price: 20, location: 'Hope Gardens'));
      expect(find.byIcon(Icons.location_on_outlined), findsOneWidget);
      await done(t);
    });
  });
}
