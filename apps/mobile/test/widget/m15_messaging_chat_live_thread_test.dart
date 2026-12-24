import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/two_member_postgrest.dart';

// M15 · the open chat and its live thread.
//
// 1. Messages that arrived while a chat was open were never marked read. The
//    screen marked the thread read once, when it opened; the stream listener
//    only replaced the list. A client reading their coach's reply as it came in
//    still had it counted unread — in the inbox badge and in the coach's view.
//    Now an emission carrying an unread message from the other person marks
//    the thread read (once per emission, for the member it was opened as).
// 2. A message still sending vanished when another message arrived. The
//    listener replaced the whole list with the server's, and the "Sending…"
//    bubble is local: it is not in the server's list until the insert lands
//    and the stream delivers it. Now the screen's own messages the stream has
//    not delivered yet stay at the end of the thread, and the server's copy,
//    when it arrives, replaces the local one: never both.
//
// The REAL screen and the REAL auth client (member A signed in); the messaging
// service is a fake whose stream the test drives.
//
// HOW TO SEE IT FAIL: copy the pre-M15 chat_screen.dart in — the "marked read"
// tests count one call, not two, and the "Sending…" tests find no "hi" after
// the coach's message arrives.

const _conv = 'conv-m15';
const _coach = 'coach-m15';
const _sending = 'Sending…';

class _Service extends Fake implements MessagingService {
  final stream = StreamController<List<Map<String, dynamic>>>.broadcast();
  List<Map<String, dynamic>> history = const [];
  final markedRead = <String>[];
  final sent = <String>[];

  /// When set, a send waits on it: the insert has not answered yet.
  Completer<void>? gate;
  bool sendResult = true;

  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async =>
      history;

  @override
  Future<void> markAsRead(String conversationId) async =>
      markedRead.add(conversationId);

  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      stream.stream;

  @override
  Future<bool> sendMessage({
    required String conversationId,
    required String content,
    Map<String, dynamic>? metadata,
    void Function(Object error)? onNotSent,
  }) async {
    sent.add(content);
    await gate?.future;
    if (!sendResult) onNotSent?.call(StateError('refused'));
    return sendResult;
  }
}

var _seq = 0;

Map<String, dynamic> _row(String sender, String content,
        {bool read = false, String? id}) =>
    {
      'id': id ?? 'srv-${_seq++}',
      'conversation_id': _conv,
      'sender_id': sender,
      'content': content,
      'is_read': read,
      'sent_at': DateTime.utc(2026, 12, 5, 9).add(Duration(minutes: _seq))
          .toIso8601String(),
    };

void main() {
  late TwoMemberPostgrest server;
  late _Service svc;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoMemberPostgrest();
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

  Future<void> open(WidgetTester t,
      {List<Map<String, dynamic>> history = const []}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    svc = _Service()..history = history;
    addTearDown(() => unawaited(svc.stream.close()));
    final container = ProviderContainer(
        overrides: [messagingServiceProvider.overrideWithValue(svc)]);
    addTearDown(container.dispose);
    container.read(selectedConversationProvider.notifier).state = {
      'id': _conv,
      'participant': {
        'id': _coach,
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

  Future<void> emit(WidgetTester t, List<Map<String, dynamic>> rows) async {
    svc.stream.add(rows);
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  }

  Finder inThread(String text) =>
      find.descendant(of: find.byType(ListView), matching: find.text(text));

  Future<void> send(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await t.pump();
    await t.tap(find.byIcon(Icons.send_rounded));
    await settle(t);
  }

  group('1 · read while open', () {
    testWidgets('a message from the coach arriving while the chat is open is '
        'marked read', (t) async {
      await open(t);
      expect(svc.markedRead, [_conv], reason: 'marked read once on open');

      await emit(t, [_row(_coach, 'Arrived while you were here')]);
      expect(inThread('Arrived while you were here'), findsOneWidget);
      expect(svc.markedRead, [_conv, _conv],
          reason: 'THE defect: an incoming unread message, seen on screen, '
              'was left unread');
      await close(t);
    });

    testWidgets('own messages and already-read ones mark nothing more',
        (t) async {
      final old = _row(_coach, 'earlier', read: true);
      await open(t, history: [old]);
      expect(svc.markedRead, [_conv]);

      await emit(t, [old, _row(memberA, 'mine, unread by the coach')]);
      expect(inThread('mine, unread by the coach'), findsOneWidget);
      expect(svc.markedRead, [_conv],
          reason: 'is_read on my own message is the coach\'s to change');
      await close(t);
    });

    testWidgets('once per emission, however many unread rows it carries',
        (t) async {
      await open(t);
      await emit(t, [
        _row(_coach, 'one'),
        _row(_coach, 'two'),
        _row(_coach, 'three'),
      ]);
      expect(svc.markedRead, [_conv, _conv]);
      await close(t);
    });

    testWidgets('after another member signs in, an emission marks nothing as '
        'them', (t) async {
      await open(t);
      await t.runAsync(() => signInAs(memberB));
      await settle(t);
      await emit(t, [_row(_coach, 'for A only')]);
      expect(svc.markedRead, [_conv], reason: 'never marked read as B');
      expect(find.text('for A only'), findsNothing);
      await close(t);
    });
  });

  // Independent security review F1: "read on screen is read" only while the
  // thread IS on screen. The coach's Reply queue is built from unread client
  // messages; one marked read under another screen, or with the app in the
  // background, dropped out of it unseen.
  group('1b · read only while the thread is in front of the member', () {
    testWidgets('a message arriving under another screen stays unread until '
        'the thread is in front again',
        (t) async {
      await open(t);
      expect(svc.markedRead, [_conv]);
      unawaited(Navigator.of(t.element(find.byType(ChatScreen)))
          .push(MaterialPageRoute<void>(builder: (_) => const Text('on top'))));
      await settle(t);
      expect(find.text('on top'), findsOneWidget,
          reason: 'guard the premise: another screen covers the chat');

      await emit(t, [_row(_coach, 'Arrived under Book a call')]);
      expect(svc.markedRead, [_conv],
          reason: 'not seen, so not read');

      // Back in front of the member (batch-2 review: any cover, not only
      // Book a call): what arrived underneath is read now.
      Navigator.of(t.element(find.text('on top'))).pop();
      await settle(t);
      expect(find.text('on top'), findsNothing);
      expect(svc.markedRead, [_conv, _conv]);
      await close(t);
    });

    testWidgets('in the background it stays unread, and is read on return',
        (t) async {
      await open(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await emit(t, [_row(_coach, 'Arrived while locked')]);
      expect(svc.markedRead, [_conv], reason: 'the phone was locked');

      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(t);
      expect(svc.markedRead, [_conv, _conv],
          reason: 'back in front of the member: now it is read');
      // Resuming restarts the auth client's token refresh timer (Supabase's
      // own lifecycle observer); a test leaves no timer behind.
      Supabase.instance.client.auth.stopAutoRefresh();
      await close(t);
    });
  });

  group('2 · a message still sending survives the stream', () {
    testWidgets('the coach writes while "hi" is sending: "hi" and its '
        '"Sending…" stay, after the coach\'s message; then exactly one "hi"',
        (t) async {
      await open(t);
      svc.gate = Completer<void>();
      await send(t, 'hi');
      expect(inThread('hi'), findsOneWidget);
      expect(find.text(_sending), findsOneWidget);

      final coachMsg = _row(_coach, 'Morning! How was the session?');
      await emit(t, [coachMsg]);
      expect(inThread('Morning! How was the session?'), findsOneWidget);
      expect(inThread('hi'), findsOneWidget,
          reason: 'THE defect: the pending bubble was dropped');
      expect(find.text(_sending), findsOneWidget,
          reason: 'still unanswered: still sending');
      expect(t.getTopLeft(inThread('hi')).dy,
          greaterThan(t.getTopLeft(inThread('Morning! How was the session?')).dy),
          reason: 'the pending message stays at the end');

      svc.gate!.complete();
      await settle(t);
      expect(inThread('hi'), findsOneWidget);
      expect(find.text(_sending), findsNothing);

      // The stream then delivers the server's copy: it replaces the local one.
      await emit(t, [coachMsg, _row(memberA, 'hi')]);
      expect(inThread('hi'), findsOneWidget, reason: 'never shown twice');
      expect(find.text(_sending), findsNothing);
      expect(reported, isEmpty);
      await close(t);
    });

    testWidgets('the server copy streams in before the insert answers: one '
        '"hi", not two', (t) async {
      await open(t);
      svc.gate = Completer<void>();
      await send(t, 'hi');

      await emit(t, [_row(_coach, 'hey'), _row(memberA, 'hi')]);
      expect(inThread('hi'), findsOneWidget,
          reason: 'the server copy replaces the local bubble');
      expect(find.text(_sending), findsNothing,
          reason: 'the server has the row: it is sent');

      svc.gate!.complete();
      await settle(t);
      expect(inThread('hi'), findsOneWidget);
      await emit(t, [_row(_coach, 'hey', id: 'srv-hey'), _row(memberA, 'hi')]);
      expect(inThread('hi'), findsOneWidget);
      await close(t);
    });

    testWidgets('an earlier "hi" already in the thread is not taken for the '
        'server copy of the new one', (t) async {
      final earlier = _row(memberA, 'hi', read: true);
      await open(t, history: [earlier]);
      expect(inThread('hi'), findsOneWidget);
      svc.gate = Completer<void>();
      await send(t, 'hi');
      expect(inThread('hi'), findsNWidgets(2));

      await emit(t, [earlier, _row(_coach, 'two his?')]);
      expect(inThread('hi'), findsNWidgets(2),
          reason: 'the earlier row is not this message');
      expect(find.text(_sending), findsOneWidget);

      svc.gate!.complete();
      await settle(t);
      await emit(t, [earlier, _row(_coach, 'two his!'), _row(memberA, 'hi')]);
      expect(inThread('hi'), findsNWidgets(2));
      await close(t);
    });

    testWidgets('a send that then fails is still taken away and handed back',
        (t) async {
      await open(t);
      svc
        ..gate = Completer<void>()
        ..sendResult = false;
      await send(t, 'hi');
      await emit(t, [_row(_coach, 'still there?')]);
      expect(inThread('hi'), findsOneWidget);

      svc.gate!.complete();
      await settle(t);
      expect(inThread('hi'), findsNothing,
          reason: 'not sent: no bubble');
      expect(find.text(_sending), findsNothing);
      expect(t.widget<TextField>(find.byType(TextField)).controller!.text, 'hi');

      await emit(t, [_row(_coach, 'still there?', id: 'srv-x')]);
      expect(inThread('hi'), findsNothing,
          reason: 'a failed message does not come back with the next emission');
      await close(t);
    });
  });
}
