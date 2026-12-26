import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 32 · LA-1 · item 7 (sweep_qa finding 8, class M27R B3-F7): chat
// marked messages read after the screen had closed.
//
// `_init` awaited `getMessages` with only an epoch/owner check (`_holds`)
// before `markAsRead`; `dispose()` does not bump the epoch, so a chat closed
// while its messages were loading still sent the `is_read = true` update:
// the unread state (shared with the sender, and the coach's Reply queue) was
// cleared for messages the member never saw. Now a closed screen marks
// nothing. An open one marks the thread read, as before.
//
// MOCKED: messagingServiceProvider (a fake MessagingService whose thread read
// is held; it counts markAsRead), as chat_send_failure_test does.
// HOW TO SEE IT FAIL: chat_screen.dart at 39be922 (log eng_la1_7_before.*).

class _FakeMessaging extends Fake implements MessagingService {
  final read = Completer<List<Map<String, dynamic>>>();
  int marks = 0;
  final _stream = StreamController<List<Map<String, dynamic>>>();

  @override
  Future<String?> getOrCreateClientCoachConversation() async => 'conv-1';

  @override
  Future<String?> getOrCreateConversationWith(String otherUserId) async =>
      'conv-1';

  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) =>
      read.future;

  @override
  Future<void> markAsRead(String conversationId) async => marks++;

  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      _stream.stream;
}

class _Client extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

const _unread = [
  {
    'id': 'm1',
    'conversation_id': 'conv-1',
    'sender_id': 'coach-1',
    'content': 'How did the squats feel?',
    'is_read': false,
    'created_at': '2026-12-25T09:00:00Z',
  }
];

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() async {
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Client(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
  });

  /// BASE with a button that opens the chat; the chat's thread read is held.
  Future<void> openChat(WidgetTester t, _FakeMessaging svc) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [messagingServiceProvider.overrideWithValue(svc)],
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const ChatScreen())),
              child: const Text('BASE'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('BASE'));
    await _settle(t);
    expect(find.byType(ChatScreen), findsOneWidget, reason: 'premise: open');
    expect(svc.read.isCompleted, isFalse, reason: 'premise: still loading');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets(
      'THE defect: the chat is closed while its messages load; when they '
      'arrive nothing is marked read', (t) async {
    final svc = _FakeMessaging();
    await openChat(t, svc);
    Navigator.of(t.element(find.byType(ChatScreen))).pop();
    await _settle(t);
    expect(find.byType(ChatScreen), findsNothing, reason: 'premise: closed');
    svc.read.complete(_unread);
    await _settle(t);
    expect(svc.marks, 0,
        reason: 'THE defect (B3-F7 class): messages the member never saw '
            'were marked read after the chat had closed');
    expect(t.takeException(), isNull);
    await close(t);
  });

  testWidgets('control: the chat still open marks the thread read once',
      (t) async {
    final svc = _FakeMessaging();
    await openChat(t, svc);
    svc.read.complete(_unread);
    await _settle(t);
    expect(find.text('How did the squats feel?'), findsOneWidget,
        reason: 'premise: the thread is shown');
    expect(svc.marks, 1, reason: 'as before: read on screen is read');
    await close(t);
  });
}
