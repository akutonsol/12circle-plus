import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · Item 3 · M23-MS-F8 (test only): `/chat` for a member with no
// coach shows the closed state, "Open a conversation from Messages." (M23
// D-08). Its test checked the words, not that the composer is inert. Nothing
// can be typed, sent or attached there: the field takes no keyboard, Send and
// Attach do nothing (no request, no notice), and nothing is written.
//
// The closed state already disables the composer (`!_closed`), so this test
// cannot fail first against the current chat_screen.dart; its power is shown
// by mutants that enable the field, Send or Attach (notes.md).
//
// The REAL service and the REAL auth client against a fake PostgREST (D-08's
// harness). MOCKED.

void main() {
  late OwnedWritesPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = OwnedWritesPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    await signInAs(memberA);
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets(
      'no coach: nothing can be typed, sent or attached, and nothing is '
      'written', (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ChatScreen())));
    await settle(t);
    expect(find.text('Open a conversation from Messages.'), findsOneWidget,
        reason: 'premise: the closed state (no coach)');
    expect(server.sent('GET', 'coach_client_relationships'), hasLength(1),
        reason: 'premise: it looked for a coach, and found none');

    // The field takes no keyboard.
    expect(t.widget<TextField>(find.byType(TextField)).enabled, isFalse);
    await t.tap(find.byType(TextField), warnIfMissed: false);
    await t.pump();
    expect(t.testTextInput.hasAnyClients, isFalse,
        reason: 'the composer took the keyboard');

    // Send and Attach do nothing.
    await t.tap(find.byIcon(Icons.send_rounded), warnIfMissed: false);
    await settle(t);
    await t.tap(find.byIcon(Icons.image_outlined), warnIfMissed: false);
    await settle(t);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'Send or Attach answered as if they could act');

    expect(server.log.where((a) => a.method != 'GET'), isEmpty,
        reason: 'nothing is written');
    expect(server.sent('POST', 'messages'), isEmpty);
    expect(reported, isEmpty);

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  });
}
