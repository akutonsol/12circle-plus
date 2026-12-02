import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/event_agenda_screen.dart';
import 'package:circle_fitness/features/classes/presentation/event_ticket_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// C14-62a2-02 · the ticket's "View Agenda" passed no owner to
// EventAgendaScreen, which then took whoever was signed in at its FIRST BUILD —
// a frame after the push. A button drawn for A, pressed after B signed in (no
// frame since), opened the agenda as B; a switch between the push and the first
// build did the same. The agenda now opens for the member the button was drawn
// for, only while they are signed in; a stale button opens nothing (recorded).
//
// HOW TO SEE IT FAIL: restore `builder: (_) => EventAgendaScreen(event: event)`
// as the button's push in event_ticket_screen.dart.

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

  Future<void> settle(WidgetTester t) =>
      settledFrames(t, server, step: const Duration(milliseconds: 20));
  Future<void> noFrame(WidgetTester t) => settledNoFrame(t, server);

  Future<void> show(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2200);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            home: EventTicketScreen(event: {
      'id': 'e1', 'title': 'Run Club', 'is_free': true, 'price': 0,
      'event_date': '2026-11-12T18:00:00+00:00',
    }))));
    await settle(t);
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  VoidCallback viewAgenda(WidgetTester t) => t
      .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'View Agenda'))
      .onPressed!;

  Iterable<String> accountChanged() => reported
      .where((f) => '${f.error}'.contains('the signed-in account changed'))
      .map((f) => f.origin);

  testWidgets('control: A opens the agenda — for A', (t) async {
    await show(t);
    viewAgenda(t)();
    await settle(t);
    final agenda = t.widget<EventAgendaScreen>(find.byType(EventAgendaScreen));
    expect(agenda.owner, memberA, reason: 'the opener names the owner');
    expect(accountChanged(), isEmpty);
    await done(t);
  });

  testWidgets("A's button pressed with B signed in and no frame since: no "
      'agenda opens, recorded', (t) async {
    await show(t);
    final tap = viewAgenda(t);
    await t.runAsync(() => signInAs(memberB));
    await noFrame(t);
    tap();
    await settle(t);
    expect(find.byType(EventAgendaScreen), findsNothing,
        reason: "THE defect: A's button opened the agenda as B");
    expect(accountChanged(), ['EventTicketScreen.viewAgenda']);
    await done(t);
  });

  testWidgets('signed out: no agenda opens (it would take whoever signs in '
      'before its first build)', (t) async {
    await show(t);
    await t.runAsync(signOut);
    await settle(t);
    viewAgenda(t)();
    await settle(t);
    expect(find.byType(EventAgendaScreen), findsNothing);
    await done(t);
  });

  testWidgets('B signs in between the push and the first build: the agenda '
      'stays A\'s', (t) async {
    await show(t);
    await t.runAsync(() async {
      viewAgenda(t)(); // pushed; its first build is the next frame
      await signInAs(memberB);
    });
    await settle(t);
    final agendas = find.byType(EventAgendaScreen);
    if (agendas.evaluate().isNotEmpty) {
      expect(t.widget<EventAgendaScreen>(agendas).owner, memberA,
          reason: 'THE defect: the agenda took B, signed in at its first build');
    }
    await done(t);
  });
}
