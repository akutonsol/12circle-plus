import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 23 · P3 · D-09: a chat photo's URL was signed once, for an hour
// (`createSignedUrl(path, 3600)`), and kept for as long as the chat stayed
// open. A bubble drawn after that hour — scrolled back into view, or rebuilt
// by any keystroke — was handed an expired URL and showed a broken image.
//
// A signed URL older than about 50 minutes is now signed again the next time
// it is asked for; within that it is reused, so a rebuild does not re-sign.
// Time comes from `localNow()` (`localDayClock`, the app's clock seam).
//
// HOW TO SEE IT FAIL: run against the worktree's chat_screen.dart from before
// this change (logs/D-09_before.log).

const _conv = 'conv-A';
const _path = 'messages/$_conv/coach-1/photo-1.jpg';

/// The real auth client, and storage that signs: counts each signing and
/// answers a URL carrying that count.
class _SigningServer extends OwnedWritesPostgrest {
  final signed = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final p = request.url.path;
    if (p.startsWith('/storage/v1/object/sign/')) {
      signed.add(p.substring('/storage/v1/object/sign/'.length));
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'signedURL':
                '/object/sign/chat-media/$_path?token=t${signed.length}',
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

class _Thread extends Fake implements MessagingService {
  final _stream = StreamController<List<Map<String, dynamic>>>();
  @override
  Future<String?> getOrCreateClientCoachConversation() async => _conv;
  @override
  Future<String?> getOrCreateConversationWith(String otherUserId) async =>
      _conv;
  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async =>
      [
        {
          'id': 'm1',
          'conversation_id': _conv,
          'sender_id': 'coach-1',
          'content': '',
          'is_read': true,
          'sent_at': '2026-12-01T10:00:00Z',
          'metadata': {'media_path': _path},
        },
      ];
  @override
  Future<void> markAsRead(String conversationId) async {}
  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      _stream.stream;
}

void main() {
  late _SigningServer server;
  final t0 = DateTime(2026, 12, 8, 9);
  var now = t0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _SigningServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    await signInAs(memberA);
    server
      ..reset()
      ..signed.clear();
    now = t0;
    localDayClock = () => now;
  });
  tearDown(() => localDayClock = DateTime.now);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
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
    await t.pumpWidget(ProviderScope(
      overrides: [messagingServiceProvider.overrideWithValue(_Thread())],
      child: const MaterialApp(home: ChatScreen()),
    ));
    await settle(t);
  }

  /// Any keystroke rebuilds the thread, and with it the photo's bubble.
  Future<void> rebuild(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  }

  String drawnUrl(WidgetTester t) =>
      (t.widget<Image>(find.byType(Image)).image as NetworkImage).url;

  testWidgets(
      'a photo signed over an hour ago is signed again when it is '
      'next drawn', (t) async {
    await open(t);
    expect(server.signed, ['chat-media/$_path'],
        reason: 'premise: signed once');
    expect(drawnUrl(t), contains('token=t1'));

    now = t0.add(const Duration(seconds: 3601));
    await rebuild(t, 'a');
    expect(server.signed, hasLength(2),
        reason: 'THE defect: the hour-long URL was kept, and had expired');
    expect(drawnUrl(t), contains('token=t2'),
        reason: 'the fresh URL is the one drawn');
    await close(t);
  });

  testWidgets('control: within the hour a rebuild reuses the signed URL',
      (t) async {
    await open(t);
    await rebuild(t, 'a');
    now = t0.add(const Duration(minutes: 49));
    await rebuild(t, 'ab');
    expect(server.signed, hasLength(1),
        reason: 'one signing per path while the URL is fresh');
    expect(drawnUrl(t), contains('token=t1'));
    await close(t);
  });

  testWidgets('re-signed once, then reused again', (t) async {
    await open(t);
    now = t0.add(const Duration(minutes: 51));
    await rebuild(t, 'a');
    expect(server.signed, hasLength(2),
        reason: 'past ~50 minutes: signed again');
    now = t0.add(const Duration(minutes: 52));
    await rebuild(t, 'ab');
    expect(server.signed, hasLength(2),
        reason: 'the new URL is fresh: not signed on every rebuild');
    await close(t);
  });
}
