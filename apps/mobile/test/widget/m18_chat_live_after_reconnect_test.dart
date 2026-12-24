import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart';

// Mission 18 · MC-1 (completeness sweep) · an open chat went quiet for good.
//
// The chat's live thread is supabase's `.stream()`. When a reconnect's re-read
// fails, supabase 2.12.2 reports the error and CLOSES the stream
// (supabase_stream_builder.dart `_getPostgrestData`: `_streamController
// ?.close()`). The chat handled the error but not the end: no new message
// arrived again until the member left the chat and came back, and nothing said
// so. Every other live stream of the same kind is opened again when it ends
// (notifications, the notification watcher, the coach dashboard:
// `reopenWhenDone`). The chat now is too: after 2 s, doubling while it keeps
// ending, and the failure is reported once.
//
// Harness: the REAL chat screen and auth client (member A); the messaging
// service is a fake whose every `messagesStream` call opens a new stream the
// test drives. MOCKED.
// HOW TO SEE IT FAIL: chat_screen.dart from
// cplus-run/mission18/before_copies/mc1/ (failfirst/m18_mc1_prefix.log).

const _conv = 'conv-m18-mc1';
const _coach = 'coach-m18-mc1';

class _Service extends Fake implements MessagingService {
  final opened = <StreamController<List<Map<String, dynamic>>>>[];

  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async =>
      [_row('m-1', 'How did it go?')];

  @override
  Future<void> markAsRead(String conversationId) async {}

  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) {
    final c = StreamController<List<Map<String, dynamic>>>();
    opened.add(c);
    return c.stream;
  }
}

Map<String, dynamic> _row(String id, String content) => {
      'id': id,
      'conversation_id': _conv,
      'sender_id': _coach,
      'content': content,
      'is_read': true,
      'sent_at': DateTime.utc(2026, 12, 7, 9, int.parse(id.split('-')[1]))
          .toIso8601String(),
    };

void main() {
  late _Service svc;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(TwoMemberPostgrest());
  });

  setUp(() async {
    await signInAs(memberA);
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

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    svc = _Service();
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
        container: container, child: const MaterialApp(home: ChatScreen())));
    await settle(t);
    expect(svc.opened, hasLength(1), reason: 'premise: the thread is live');
  }

  Finder inThread(String text) =>
      find.descendant(of: find.byType(ListView), matching: find.text(text));

  /// What supabase does when a reconnect's re-read fails: the error, then
  /// the end of the stream.
  Future<void> reconnectReadFails(WidgetTester t) async {
    final live = svc.opened.last;
    live.addError(StateError('re-read after reconnect failed'));
    // Not awaited: the done future of a stream no one listens to any more
    // never completes.
    unawaited(live.close());
    await settle(t);
  }

  testWidgets(
      'a thread whose stream ended is opened again, and the next message '
      'arrives', (t) async {
    await open(t);
    await reconnectReadFails(t);
    // review_post PT-3: checked while it waits to reopen, before the reopened
    // stream delivers the thread again (which would hide a cleared one).
    expect(inThread('How did it go?'), findsOneWidget,
        reason: 'the thread on screen is kept while it reconnects');
    await t.pump(const Duration(seconds: 3));
    await settle(t);
    expect(svc.opened, hasLength(2),
        reason: 'THE defect: the ended stream was never opened again');
    svc.opened.last.add([
      _row('m-1', 'How did it go?'),
      _row('m-2', 'Arrived after the reconnect'),
    ]);
    await settle(t);
    expect(inThread('Arrived after the reconnect'), findsOneWidget,
        reason: 'THE defect: no message arrived again in the open chat');
    expect(inThread('How did it go?'), findsOneWidget,
        reason: 'the thread on screen was kept');
    expect(reported.map((f) => f.origin), ['ChatScreen.messagesStream'],
        reason: 'the failure is recorded, once');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2));
  });

  testWidgets('while it keeps ending, it waits longer each time (2 s, 4 s)',
      (t) async {
    await open(t);
    await reconnectReadFails(t);
    await t.pump(const Duration(seconds: 3));
    await settle(t);
    expect(svc.opened, hasLength(2));
    // [reconnectReadFails] settles for 1 s of fake time; a reopen calls
    // `messagesStream` synchronously when its timer fires, so the count is
    // read straight after each pump.
    await reconnectReadFails(t); // 1 s since it ended
    await t.pump(const Duration(seconds: 2)); // 3 s
    expect(svc.opened, hasLength(2), reason: 'not yet: the wait doubled');
    await t.pump(const Duration(milliseconds: 1100)); // 4.1 s
    expect(svc.opened, hasLength(3));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2));
  });

  // review_post PT-4: the control below closes the stream after the chat is
  // gone (its subscription already cancelled, so no retry is ever scheduled).
  // This one leaves while a reopen is waiting.
  testWidgets('a chat left while it waits to reopen opens nothing more',
      (t) async {
    await open(t);
    await reconnectReadFails(t); // a reopen is now due in 2 s
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2));
    expect(svc.opened, hasLength(1),
        reason: 'the waiting reopen is cancelled with the chat');
  });

  testWidgets('control: a chat that was left opens nothing more', (t) async {
    await open(t);
    final live = svc.opened.last;
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
    unawaited(live.close());
    await t.pump(const Duration(minutes: 2));
    expect(svc.opened, hasLength(1),
        reason: 'leaving the chat stops the reopening');
  });
}
