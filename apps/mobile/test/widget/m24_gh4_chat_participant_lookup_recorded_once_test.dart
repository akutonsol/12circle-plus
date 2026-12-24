import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · M24-NF-GH-4 (REVIEW_I3_GH GH-4, the MS-F10 residual): a chat
// opened to a NAMED participant with no thread id finds its thread with
// `MessagingService.getOrCreateConversationWith`. In lib/ that happens only
// from the coach dashboard's Message, after its own lookup
// (`getOrCreateCoachClientConversation`) answered null; Messages always
// opens a chat with its thread id. When that RPC failed,
// the service recorded the failure and answered null; ChatScreen._init then
// took the null as "no conversation" and recorded it a second time, as
// "no conversation for participant", which is not what happened.
//
// The service now does what its client-coach sibling has done since M23
// D-08: record, answer null only when another account is signed in, and
// otherwise PROPAGATE. ChatScreen (its only caller in lib/) already treats a
// thrown lookup as the failure state without recording it again (MS-F10).
// What the member sees is unchanged: the same failure state and Try again.
//
// The REAL service and the REAL auth client against a fake PostgREST (D-08's
// and MS-F10's harness). MOCKED.
// HOW TO SEE IT FAIL: messaging_service.dart from
// mission24/impl/I3_GH2/before/.

const _svc = 'MessagingService.getOrCreateConversationWith';
const _rpc = 'get_or_create_conversation';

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

  /// /chat opened to a named participant, with no thread id yet.
  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(selectedConversationProvider.notifier).state = {
      'id': null,
      'participant': {
        'id': 'coach-1',
        'first_name': 'Nadia',
        'last_name': 'Rahman',
        'role': 'coach',
      },
    };
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: ChatScreen()),
    ));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  }

  /// What the member sees when the thread could not be found: unchanged by
  /// this fix (it is asserted the same way against the old service).
  void failureStateShown() {
    expect(find.text("Couldn't open this conversation"), findsOneWidget,
        reason: "the screen's failure state");
    expect(find.text('This is a connection problem, not an empty thread.'),
        findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Nadia Rahman'), findsOneWidget,
        reason: 'the participant it was opened to');
    expect(find.text('Open a conversation from Messages.'), findsNothing,
        reason: 'not the closed ("nobody to message") state');
    expect(find.byType(SnackBar), findsNothing);
  }

  group('GH-4 · the screen', () {
    testWidgets('a conversation RPC that fails is recorded once, not twice',
        (t) async {
      server.fails.add('POST $_rpc:$memberA');
      await open(t);
      expect(server.sent('POST', _rpc), hasLength(1), reason: 'premise');
      failureStateShown();
      expect(origins(), [_svc],
          reason: 'THE defect (GH-4): recorded by the service, then again by '
              'the screen as "no conversation for participant"');
      await close(t);
    });

    testWidgets(
        'each failed lookup is recorded once: Try again that fails again is '
        'recorded once more, and one that succeeds is not', (t) async {
      server.fails.add('POST $_rpc:$memberA');
      await open(t);
      expect(origins(), [_svc], reason: 'one record for the first lookup');

      await t.tap(find.text('Try again'));
      await settle(t);
      failureStateShown();
      expect(origins(), [_svc, _svc],
          reason: 'one record per failed lookup, not one per screen');

      server.fails.clear();
      server.rpcs[_rpc] = 'conv-A';
      await t.tap(find.text('Try again'));
      await settle(t);
      expect(find.text("Couldn't open this conversation"), findsNothing,
          reason: 'premise: the conversation opened');
      expect(find.text('Try again'), findsNothing);
      expect(lookups(), [_svc, _svc], reason: 'nothing more failed');
      await close(t);
    });

    testWidgets('control: the RPC answers, the thread opens, nothing recorded',
        (t) async {
      server.rpcs[_rpc] = 'conv-A';
      await open(t);
      expect(find.text("Couldn't open this conversation"), findsNothing);
      expect(find.text('Nadia Rahman'), findsOneWidget);
      expect(lookups(), isEmpty);
      await close(t);
    });
  });

  group('GH-4 · the service (as its D-08 sibling)', () {
    test('a failed RPC is recorded once and propagates', () async {
      server.fails.add('POST $_rpc:$memberA');
      Object? thrown;
      String? answer;
      try {
        answer = await MessagingService().getOrCreateConversationWith('x');
      } catch (e) {
        thrown = e;
      }
      expect(answer, isNull, reason: 'premise: no conversation id');
      expect(thrown, isNotNull,
          reason: 'THE defect (GH-4): a failed RPC was answered as null, '
              'which the caller cannot tell from "no conversation"');
      expect(origins(), [_svc]);
    });

    test('control: another account signed in meanwhile is null, recorded once',
        () async {
      server.rpcs[_rpc] = 'conv-A';
      final hold = server.holds['POST $_rpc:$memberA'] = Completer<void>();
      final answer = MessagingService().getOrCreateConversationWith('x');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await signInAs(memberB);
      hold.complete();
      expect(await answer, isNull);
      expect(origins(), [_svc]);
    });

    test('control: nobody signed in is null, nothing asked or recorded',
        () async {
      await signOut();
      expect(await MessagingService().getOrCreateConversationWith('x'), isNull);
      expect(server.sent('POST', _rpc), isEmpty);
      expect(reported, isEmpty);
    });
  });
}
