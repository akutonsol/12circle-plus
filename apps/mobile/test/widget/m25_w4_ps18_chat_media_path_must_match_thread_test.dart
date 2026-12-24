import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W4 · PS-I4-18 (REVIEW_I4_PAGINATION_STORAGE I4-18): a chat
// bubble signed whatever `metadata.media_path` the sender wrote. Storage
// (migration 130) lets a participant read any object of a conversation they
// are in, so a sender who knew the id of ANOTHER conversation the recipient
// is in (a coach's other client, say) could make the recipient's app draw a
// photo from that conversation inside this thread.
//
// Now a bubble signs a path only when it is this thread's own photo by that
// message's sender: exactly `messages/<this conversation>/<sender_id>/<file>`
// (ChatMediaPath, the shape the app itself stores). Any other path is not
// signed and shows the existing broken-image mark. Nothing new is said.
//
// Harness: m24_gh2_chat_photo_late_signing_other_path_test's (the real auth
// client; storage that signs and counts; an image client). MOCKED.
// HOW TO SEE IT FAIL: chat_screen.dart and chat_media_path.dart from
// cplus-run/mission25/impl/W4/before/ (logs/PS-I4-18_before.log).

const _conv = 'conv-A';
const _sender = 'coach-1';
const _own = 'messages/$_conv/$_sender/1757000000000.jpg';

/// A 1x1 PNG.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAABmJLR0QA/wD/AP+gvaeTAAAA'
    'CXBIWXMAAAsTAAALEwEAmpwYAAAAB3RJTUUH5gMQFwcdLl4wmwAAAAtJREFUCNdjYAACAAAF'
    'AAHiJgWbAAAAAElFTkSuQmCC');

/// Storage that signs every object, noting each one signed.
class _SigningServer extends OwnedWritesPostgrest {
  final signed = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final p = Uri.decodeComponent(request.url.path);
    if (p.startsWith('/storage/v1/object/sign/')) {
      final object = p.substring('/storage/v1/object/sign/'.length);
      signed.add(object.substring('chat-media/'.length));
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'signedURL': '/object/sign/$object?token=t${signed.length}',
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

/// Serves every image URL as [_png].
class _ImageClient extends Fake implements HttpClient {
  @override
  bool autoUncompress = false;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _ImageRequest();
}

class _ImageRequest extends Fake implements HttpClientRequest {
  @override
  Future<HttpClientResponse> close() async => _ImageResponse();
}

class _ImageResponse extends Fake implements HttpClientResponse {
  @override
  int get statusCode => 200;
  @override
  int get contentLength => _png.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(void Function(List<int> event)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    return Stream<List<int>>.value(_png).listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }
}

Map<String, dynamic> _photoRow(String path, {String sender = _sender}) => {
      'id': 'm1',
      'conversation_id': _conv,
      'sender_id': sender,
      'content': '[photo]',
      'is_read': true,
      'sent_at': '2026-12-01T10:00:00Z',
      'metadata': {'type': 'image', 'media_path': path},
    };

class _Thread extends Fake implements MessagingService {
  _Thread(this.rows);
  final List<Map<String, dynamic>> rows;
  final _stream = StreamController<List<Map<String, dynamic>>>();

  @override
  Future<String?> getOrCreateClientCoachConversation() async => _conv;
  @override
  Future<String?> getOrCreateConversationWith(String otherUserId) async =>
      _conv;
  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async =>
      rows;
  @override
  Future<void> markAsRead(String conversationId) async {}
  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      _stream.stream;
}

void main() {
  late _SigningServer server;
  final reported = <AppFailure>[];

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
    reported.clear();
    setFailureSink(reported.add);
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, Map<String, dynamic> row) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    debugNetworkImageHttpClientProvider = () => _ImageClient();
    await t.pumpWidget(ProviderScope(
      overrides: [
        messagingServiceProvider.overrideWithValue(_Thread([row])),
      ],
      child: const MaterialApp(home: ChatScreen()),
    ));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
    debugNetworkImageHttpClientProvider = null;
  }

  final broken = find.byIcon(Icons.broken_image_outlined);

  /// The photo's pixels are on screen.
  bool photoShown(WidgetTester t) =>
      t.widgetList<RawImage>(find.byType(RawImage)).any((r) => r.image != null);

  for (final (what, path, sender) in [
    (
      'another conversation the recipient is in',
      'messages/conv-B/$_sender/1757000000000.jpg',
      _sender
    ),
    (
      'this conversation, but another uploader than the sender',
      'messages/$_conv/someone-else/1757000000000.jpg',
      _sender
    ),
    (
      'this conversation and sender, one folder deeper',
      'messages/$_conv/$_sender/x/1757000000000.jpg',
      _sender
    ),
    (
      'not the messages namespace',
      'other/$_conv/$_sender/1757000000000.jpg',
      _sender
    ),
  ]) {
    testWidgets('a media_path naming $what is not signed: the broken mark',
        (t) async {
      await open(t, _photoRow(path, sender: sender));
      expect(find.byType(ListView), findsOneWidget,
          reason: 'premise: the thread is drawn');
      expect(server.signed, isEmpty,
          reason: 'THE defect: the bubble signed a path the sender wrote, '
              'outside this thread\'s own photos: ${server.signed}');
      expect(broken, findsOneWidget);
      expect(photoShown(t), isFalse);
      expect(find.text('[photo]'), findsNothing,
          reason: 'still an image bubble, not its text');
      await close(t);
    });
  }

  // M25 · W45b · A5 (REVIEW_W4 F5): a refused path left no trace. A row
  // rewritten to name another thread's or another uploader's object is the
  // abuse PS-I4-18 closes; it is now recorded, once per open (as a failed
  // signature is, `ChatScreen.signMedia`), by what happened, never the path.
  // Nothing on screen changes.
  testWidgets(
      'refused paths are recorded once per open, without the path; still '
      'never signed', (t) async {
    const other = 'messages/conv-B/$_sender/1757000000000.jpg';
    const deeper = 'messages/$_conv/someone-else/1757000000001.jpg';
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    debugNetworkImageHttpClientProvider = () => _ImageClient();
    await t.pumpWidget(ProviderScope(
      overrides: [
        messagingServiceProvider.overrideWithValue(_Thread([
          _photoRow(other),
          {..._photoRow(deeper), 'id': 'm2', 'sent_at': '2026-12-01T10:01:00Z'},
        ])),
      ],
      child: const MaterialApp(home: ChatScreen()),
    ));
    await settle(t);
    expect(broken, findsNWidgets(2), reason: 'premise: both refused');
    // A rebuild (a keystroke in the composer) asks the resolver again.
    await t.enterText(find.byType(TextField), 'hi');
    await settle(t);
    expect(server.signed, isEmpty, reason: 'premise: nothing signed');
    final records =
        reported.where((f) => f.origin == 'ChatScreen.mediaNotThisThread');
    expect(records, hasLength(1),
        reason: 'THE defect: a refused path was recorded nowhere');
    expect('${records.single.error}', isNot(contains('conv-B')));
    expect('${records.single.error}', isNot(contains('someone-else')));
    expect(reported, hasLength(1), reason: 'nothing else is recorded');
    await close(t);
  });

  testWidgets(
      'control: this thread\'s own photo by its sender is signed and '
      'drawn', (t) async {
    await open(t, _photoRow(_own));
    expect(server.signed, [_own]);
    expect(broken, findsNothing);
    expect(photoShown(t), isTrue);
    expect(reported, isEmpty);
    await close(t);
  });
}
