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

// Mission 19 · core sweep MP-2 · a message sent while "Couldn't open this
// conversation" is shown was saved with nothing on screen.
//
// When the thread's read failed, the chat showed its failure state (which
// hides the message list) but kept the composer live, and Send refused only
// when there was no conversation id — which there was. The text cleared, the
// insert went through, the optimistic bubble went into a list that is not
// drawn, and no word was said: the member saw their text vanish and was
// likely to send it again. Now Send (and Attach) while the thread could not
// be read is refused like a conversation not resolved yet: the text is kept
// and "This conversation isn't ready yet — try again in a moment." is said.
//
// MOCKED: as chat_send_failure_test (a fake MessagingService through
// messagingServiceProvider; every HTTP request answered and recorded), with
// the thread's read failing on demand.
// HOW TO SEE IT FAIL: chat_screen.dart from
// cplus-run/mission19/before_copies/mp2/.

const _notReady = "This conversation isn't ready yet — try again in a moment.";
const _text = 'Hello coach';

class _FakeMessaging extends Fake implements MessagingService {
  String? conversationId = 'conv-1';
  bool sendResult = true;
  final sent = <String>[];

  /// When set, a send waits on this, so a test can act while it is in flight.
  Completer<void>? gate;
  final _stream = StreamController<List<Map<String, dynamic>>>();

  @override
  Future<String?> getOrCreateClientCoachConversation() async => conversationId;

  @override
  Future<String?> getOrCreateConversationWith(String otherUserId) async =>
      conversationId;

  /// M19 · MP-2: the thread's read fails while this is set.
  bool readFails = false;

  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async {
    if (readFails) {
      throw const PostgrestException(message: 'upstream down', code: '500');
    }
    return const [];
  }

  @override
  Future<void> markAsRead(String conversationId) async {}

  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      _stream.stream;

  /// What the real service hands `onNotSent` when the row did not land. A
  /// connection failure by default, which is what these tests were written
  /// against; P0-FL-13 sets a server refusal to check the other hint.
  Object sendError = http.ClientException('Connection refused');

  @override
  Future<bool> sendMessage({
    required String conversationId,
    required String content,
    Map<String, dynamic>? metadata,
    void Function(Object error)? onNotSent,
  }) async {
    sent.add(content);
    await gate?.future;
    if (!sendResult) onNotSent?.call(sendError);
    return sendResult;
  }
}

/// Answers every request and remembers which ones were made.
class _RecordingClient extends http.BaseClient {
  final requests = <String>[];

  bool get awardedPoints =>
      requests.any((r) => r.contains('/rpc/award_points'));

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add('${request.method} ${request.url.path}');
    return http.StreamedResponse(
      Stream.value(utf8.encode('[]')),
      200,
      headers: {'content-type': 'application/json'},
    );
  }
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

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

late _RecordingClient _http;

Future<void> _openChat(WidgetTester t, _FakeMessaging svc) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1200, 2400);
  addTearDown(t.view.reset);
  _http.requests.clear();

  await t.pumpWidget(ProviderScope(
    overrides: [messagingServiceProvider.overrideWithValue(svc)],
    child: const MaterialApp(home: ChatScreen()),
  ));
  await _settle(t);
}

Future<void> _type(WidgetTester t, String text) async {
  await t.enterText(find.byType(TextField), text);
  await t.pump();
}

Future<void> _tapSend(WidgetTester t) async {
  await t.tap(find.byIcon(Icons.send_rounded));
  await _settle(t);
}

String _input(WidgetTester t) =>
    t.widget<TextField>(find.byType(TextField)).controller!.text;

void main() {
  setUpAll(() async {
    _http = _RecordingClient();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _http,
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
  });

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets(
      'thread unread: Send sends nothing, keeps the text, and says the '
      'conversation is not ready', (t) async {
    final svc = _FakeMessaging()..readFails = true;
    await _openChat(t, svc);
    expect(find.text("Couldn't open this conversation"), findsOneWidget,
        reason: 'premise: the failure state, the list hidden');
    await _type(t, _text);
    await _tapSend(t);
    expect(svc.sent, isEmpty,
        reason: 'THE defect: sent into a thread that is not on screen');
    expect(_input(t), _text, reason: 'THE defect: the text vanished');
    expect(find.text(_notReady), findsOneWidget,
        reason: 'THE defect: no word at all');
    expect(_http.awardedPoints, isFalse);
    await close(t);
  });

  testWidgets('control: after Try again reads the thread, the send goes',
      (t) async {
    final svc = _FakeMessaging()..readFails = true;
    await _openChat(t, svc);
    svc.readFails = false;
    await t.tap(find.text('Try again'));
    await _settle(t);
    expect(find.text("Couldn't open this conversation"), findsNothing);
    await _type(t, _text);
    await _tapSend(t);
    expect(svc.sent, [_text]);
    expect(_input(t), isEmpty);
    expect(find.text(_notReady), findsNothing);
    await close(t);
  });
}
