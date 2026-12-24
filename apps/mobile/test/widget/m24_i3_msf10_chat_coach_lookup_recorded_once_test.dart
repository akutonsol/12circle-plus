import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · Item 3 · M23-MS-F10: `/chat` with no selection looks up the
// client's coach conversation. Since M23 D-08 a failed lookup is recorded by
// the service (`MessagingService.getOrCreateClientCoachConversation`) and
// THROWN; the screen catches it and shows its failure state. It then recorded
// the same failure a second time, as "no conversation for participant"
// (`ChatScreen._init`), which is not what happened. Each failed lookup is now
// recorded once, by the service. A lookup that answers "no conversation"
// without failing is unchanged.
//
// The REAL service and the REAL auth client against a fake PostgREST (D-08's
// harness). MOCKED.
// HOW TO SEE IT FAIL: chat_screen.dart from mission24/impl/I3_GH/before/.

const _service = 'MessagingService.getOrCreateClientCoachConversation';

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

  Iterable<String> origins() => reported.map((f) => f.origin);

  /// What was recorded about finding the conversation. (Once it opens, this
  /// harness has no realtime server, so the live stream records its own
  /// failure, `ChatScreen.messagesStream`; that is not a lookup.)
  Iterable<String> lookups() =>
      origins().where((o) => o != 'ChatScreen.messagesStream');

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ChatScreen())));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  }

  testWidgets('a coach read that fails is recorded once, not twice', (t) async {
    server.fails.add('GET coach_client_relationships:$memberA');
    await open(t);
    expect(find.text("Couldn't open this conversation"), findsOneWidget,
        reason: "premise: the screen's failure state");
    expect(find.text('Try again'), findsOneWidget, reason: 'premise');
    expect(origins(), [_service],
        reason: 'THE defect (MS-F10): recorded by the service, then again '
            'by the screen as "no conversation for participant"');
    await close(t);
  });

  testWidgets('a conversation RPC that fails is recorded once', (t) async {
    server.rows['coach_client_relationships:$memberA'] = [
      {'coach_id': 'coach-of-A'}
    ];
    server.fails.add('POST get_or_create_conversation:$memberA');
    await open(t);
    expect(find.text("Couldn't open this conversation"), findsOneWidget,
        reason: 'premise');
    expect(origins(), [_service]);
    await close(t);
  });

  testWidgets(
      'each failed lookup is recorded: Try again that fails again is '
      'recorded once more, and one that succeeds is not', (t) async {
    server.fails.add('GET coach_client_relationships:$memberA');
    await open(t);
    expect(origins(), [_service], reason: 'premise');

    await t.tap(find.text('Try again'));
    await settle(t);
    expect(find.text("Couldn't open this conversation"), findsOneWidget);
    expect(origins(), [_service, _service],
        reason: 'one record per failed lookup, not one per screen');

    server.fails.clear();
    server.rows['coach_client_relationships:$memberA'] = [
      {'coach_id': 'coach-of-A'}
    ];
    server.rpcs['get_or_create_conversation'] = 'conv-A';
    await t.tap(find.text('Try again'));
    await settle(t);
    expect(find.text("Couldn't open this conversation"), findsNothing,
        reason: 'premise: the conversation opened');
    expect(lookups(), [_service, _service], reason: 'nothing failed');
    await close(t);
  });

  testWidgets('control: no coach is the closed state, and nothing is recorded',
      (t) async {
    await open(t);
    expect(find.text('Open a conversation from Messages.'), findsOneWidget);
    expect(reported, isEmpty);
    await close(t);
  });
}
