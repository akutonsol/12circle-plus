import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 23 · P3 · D-08 (category-1 part): `/chat` opened with no selection
// for a member who has no coach (a coach's own account, or a client with no
// active relationship) said "This is a connection problem, not an empty
// thread", with a Try again that could never succeed.
//
// `MessagingService.getOrCreateClientCoachConversation` answered null for
// "no active coach" AND for every failure, so the screen could only call both
// a failure. The service now answers null for "no coach" and propagates a
// failure (recorded first); the screen shows its existing closed state with
// `_noConversationMessage` for the former and keeps the failure state for the
// latter.
//
// The REAL service and the REAL auth client against a fake PostgREST.
// The wrong-coach-thread half of D-08 is UNCONFIRMED and out of scope.
//
// HOW TO SEE IT FAIL: run against the worktree's messaging_service.dart and
// chat_screen.dart from before this change (logs/D-08_before.log).

const _noConversation = 'Open a conversation from Messages.';
const _connection = 'This is a connection problem, not an empty thread.';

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

  group('the service tells "no coach" from a failure', () {
    test('a failed coach read is a failure, not "no coach"', () async {
      server.fails.add('GET coach_client_relationships:$memberA');
      await expectLater(MessagingService().getOrCreateClientCoachConversation(),
          throwsA(anything),
          reason: 'THE defect: a failed read answered null, which the chat '
              'can only show as one thing');
      expect(
          origins(), ['MessagingService.getOrCreateClientCoachConversation']);
    });

    test('a failed conversation RPC is a failure, not "no coach"', () async {
      server.rows['coach_client_relationships:$memberA'] = [
        {'coach_id': 'coach-of-A'}
      ];
      server.fails.add('POST get_or_create_conversation:$memberA');
      await expectLater(MessagingService().getOrCreateClientCoachConversation(),
          throwsA(anything));
      expect(origins(), hasLength(1), reason: 'recorded once');
    });

    test('control: no active coach is null, and nothing is recorded', () async {
      expect(await MessagingService().getOrCreateClientCoachConversation(),
          isNull);
      expect(reported, isEmpty);
    });

    test('control: an active coach is their conversation', () async {
      server.rows['coach_client_relationships:$memberA'] = [
        {'coach_id': 'coach-of-A'}
      ];
      server.rpcs['get_or_create_conversation'] = 'conv-A';
      expect(await MessagingService().getOrCreateClientCoachConversation(),
          'conv-A');
      expect(reported, isEmpty);
    });
  });

  // F1 (review of D-08): the client path now calls the conversation RPC itself,
  // so it carries its own after-the-RPC account check. The client-side twin of
  // conversation_keeps_its_owner_test's "an id opened by A is not handed to B".
  group('the client path: an id opened by A is not handed to B', () {
    /// Waits (real time) until A's conversation RPC has reached the server.
    Future<void> rpcArrived() async {
      for (var i = 0;
          i < 200 &&
              server
                  .sent('POST', 'get_or_create_conversation', memberA)
                  .isEmpty;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(server.sent('POST', 'get_or_create_conversation', memberA),
          hasLength(1),
          reason: "premise: A's RPC is on its way when B signs in");
    }

    test('the service answers null, recorded once, and nothing is asked as B',
        () async {
      server.rows['coach_client_relationships:$memberA'] = [
        {'coach_id': 'coach-of-A'}
      ];
      server.rpcs['get_or_create_conversation'] = 'conv-A';
      final hold = server.holds['POST get_or_create_conversation:$memberA'] =
          Completer<void>();
      final answer = MessagingService().getOrCreateClientCoachConversation();
      await rpcArrived();
      await signInAs(memberB);
      hold.complete();
      expect(await answer, isNull,
          reason: "A's conversation id must not be handed over once B is "
              'signed in');
      expect(
          origins(), ['MessagingService.getOrCreateClientCoachConversation']);
      expect(server.log.where((a) => a.who == memberB), isEmpty);
    });

    testWidgets(
        '/chat: nothing of A\'s is shown to B, and nothing is read as B',
        (t) async {
      server.rows['coach_client_relationships:$memberA'] = [
        {'coach_id': 'coach-of-A'}
      ];
      server.rpcs['get_or_create_conversation'] = 'conv-A';
      final hold = server.holds['POST get_or_create_conversation:$memberA'] =
          Completer<void>();
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 2400);
      addTearDown(t.view.reset);
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: ChatScreen())));
      await t.pump();
      await t.runAsync(rpcArrived);
      await t.runAsync(() => signInAs(memberB));
      hold.complete();
      for (var i = 0; i < 10; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)));
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(server.log.where((a) => a.who == memberB), isEmpty,
          reason: "B asked for nothing: no thread, no read-mark");
      expect(server.sent('GET', 'messages'), isEmpty,
          reason: "A's thread was not read for anyone");
      expect(find.text(_connection), findsNothing);
      expect(find.text('Try again'), findsNothing);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 7));
    });
  });

  group('/chat with no selection', () {
    Future<void> open(WidgetTester t) async {
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 2400);
      addTearDown(t.view.reset);
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: ChatScreen())));
      for (var i = 0; i < 10; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 7));
    }

    testWidgets(
        'no coach: "Open a conversation from Messages.", not a '
        'connection problem', (t) async {
      await open(t);
      expect(server.sent('GET', 'coach_client_relationships'), hasLength(1),
          reason: 'premise: it looked for a coach, and found none');
      expect(find.text(_connection), findsNothing,
          reason: 'THE defect: "no coach" was told as a connection problem');
      expect(find.text('Try again'), findsNothing,
          reason: 'a retry that cannot succeed');
      expect(find.text(_noConversation), findsOneWidget);
      expect(origins(), isEmpty, reason: 'no coach is not a failure');
      await close(t);
    });

    testWidgets(
        'control: a failed coach read is still a connection problem, '
        'with Try again', (t) async {
      server.fails.add('GET coach_client_relationships:$memberA');
      await open(t);
      expect(find.text("Couldn't open this conversation"), findsOneWidget);
      expect(find.text(_connection), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text(_noConversation), findsNothing);
      expect(origins(),
          contains('MessagingService.getOrCreateClientCoachConversation'));
      await close(t);
    });

    testWidgets(
        'control: a failed conversation RPC is still a connection '
        'problem', (t) async {
      server.rows['coach_client_relationships:$memberA'] = [
        {'coach_id': 'coach-of-A'}
      ];
      server.fails.add('POST get_or_create_conversation:$memberA');
      await open(t);
      expect(find.text(_connection), findsOneWidget);
      expect(find.text(_noConversation), findsNothing);
      await close(t);
    });
  });
}
