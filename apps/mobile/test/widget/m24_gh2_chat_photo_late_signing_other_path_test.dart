import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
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

// Mission 24 · REVIEW_I3_GH GH-2 (test gap): chat_screen.dart's
// `_PrivateImageState._resolve` takes a signing's answer only if that signing
// is still the bubble's current one (`identical(_url, url)`), both for the
// URL it keeps on screen (`_shown`, M23-MS-F2 / REVIEW_P2 F-4) and for the
// "failed" mark (REVIEW_P2 F-3). Nothing tested either check.
//
// The race: the thread list is unkeyed, so a live delivery can hand a bubble
// ANOTHER message's photo path while the old path's signing is still out.
// That old signing then answers late. If the bubble took it, it would draw
// the other message's photo: while the new path signs, after the new path's
// signing fails (F-4 keeps `_shown`), and while a later re-sign is out
// (MS-F2). If it took a late FAILURE, the new photo would count as failed
// and would no longer be signed again when its URL ages (D-09).
//
// Harness: m24_i3_msf3_msf2_p2f4_p2f3_chat_photo_resign_test.dart's (the real
// auth client; storage that signs and counts; time from `localNow()`; an
// image client so a signed URL's photo loads), with a hold and a failure per
// path. MOCKED.
// HOW TO SEE IT FAIL: these tests pin a check that is already there, so they
// cannot fail first. Drop `identical(_url, url) &&` from the success handler
// in `_PrivateImageState._resolve` (mutant GH2_M1), or the `identical` check
// from its error handler (GH2_M2).

const _conv = 'conv-A';
const _path = 'messages/$_conv/coach-1/photo-1.jpg';
const _path2 = 'messages/$_conv/coach-1/photo-2.jpg';

/// A 1x1 PNG.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAABmJLR0QA/wD/AP+gvaeTAAAA'
    'CXBIWXMAAAsTAAALEwEAmpwYAAAAB3RJTUUH5gMQFwcdLl4wmwAAAAtJREFUCNdjYAACAAAF'
    'AAHiJgWbAAAAAElFTkSuQmCC');

/// Storage that signs, counting each signing; the URL carries the path and
/// the count. A path in [signHolds] waits for its completer; a path in
/// [signFails] is then refused (a storage 500). (Not `holds`/`fails`: those
/// are the PostgREST fake's own.)
class _SigningServer extends OwnedWritesPostgrest {
  final signed = <String>[];
  final signHolds = <String, Completer<void>>{};
  final signFails = <String>{};

  void clearSigning() {
    signed.clear();
    for (final h in signHolds.values) {
      if (!h.isCompleted) h.complete();
    }
    signHolds.clear();
    signFails.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final p = request.url.path;
    if (p.startsWith('/storage/v1/object/sign/')) {
      final object = p.substring('/storage/v1/object/sign/'.length);
      signed.add(object);
      final n = signed.length;
      final path = object.substring('chat-media/'.length);
      final h = signHolds[path];
      if (h != null) await h.future;
      if (signFails.contains(path)) {
        return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({
              'statusCode': '500',
              'error': 'internal',
              'message': 'refused',
            }))),
            500,
            request: request,
            headers: {'content-type': 'application/json'});
      }
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'signedURL': '/object/sign/$object?token=t$n',
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

/// Serves every image URL as [_png], noting each URL asked for.
class _ImageClient extends Fake implements HttpClient {
  final asked = <String>[];

  @override
  bool autoUncompress = false;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    asked.add('$url');
    return _ImageRequest();
  }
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

Map<String, dynamic> _photoRow(String id, String path) => {
      'id': id,
      'conversation_id': _conv,
      'sender_id': 'coach-1',
      'content': '',
      'is_read': true,
      'sent_at': '2026-12-01T10:00:00Z',
      'metadata': {'media_path': path},
    };

class _Thread extends Fake implements MessagingService {
  final _stream = StreamController<List<Map<String, dynamic>>>();

  /// What the live stream delivers next.
  void push(List<Map<String, dynamic>> rows) =>
      _stream.add([for (final r in rows) Map<String, dynamic>.from(r)]);
  @override
  Future<String?> getOrCreateClientCoachConversation() async => _conv;
  @override
  Future<String?> getOrCreateConversationWith(String otherUserId) async =>
      _conv;
  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async =>
      [_photoRow('m1', _path)];
  @override
  Future<void> markAsRead(String conversationId) async {}
  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      _stream.stream;
}

void main() {
  late _SigningServer server;
  late _Thread thread;
  late _ImageClient images;
  final reported = <AppFailure>[];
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
      ..clearSigning();
    now = t0;
    localDayClock = () => now;
    reported.clear();
    setFailureSink(reported.add);
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  });
  tearDown(() {
    localDayClock = DateTime.now;
    resetFailureSink();
  });

  Iterable<AppFailure> signFailures() =>
      reported.where((f) => f.origin == 'ChatScreen.signMedia');

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    images = _ImageClient();
    debugNetworkImageHttpClientProvider = () => images;
    thread = _Thread();
    await t.pumpWidget(ProviderScope(
      overrides: [messagingServiceProvider.overrideWithValue(thread)],
      child: const MaterialApp(home: ChatScreen()),
    ));
    await settle(t);
  }

  /// Any keystroke rebuilds the thread, and with it the photo's bubble.
  Future<void> type(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await settle(t);
  }

  /// Lets a held signing answer.
  Future<void> release(WidgetTester t, String path) async {
    server.signHolds[path]!.complete();
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    for (final h in server.signHolds.values) {
      if (!h.isCompleted) h.complete();
    }
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
    debugNetworkImageHttpClientProvider = null;
  }

  final spinner = find.byType(CircularProgressIndicator);
  final broken = find.byIcon(Icons.broken_image_outlined);

  Iterable<String> drawn(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url);

  /// The photo's pixels are on screen.
  bool photoShown(WidgetTester t) =>
      t.widgetList<RawImage>(find.byType(RawImage)).any((r) => r.image != null);

  /// photo-1 was never on screen, nor even downloaded: its signing was still
  /// out when its bubble was handed photo-2.
  void neverPhoto1(WidgetTester t, String when) {
    expect(drawn(t).where((u) => u.contains('photo-1')), isEmpty,
        reason: 'THE race (GH-2), $when: the bubble now shows message m2, and '
            "m1's photo is another message's photo");
    expect(images.asked.where((u) => u.contains('photo-1')), isEmpty,
        reason: 'THE race (GH-2), $when: photo-1 was never to be loaded');
  }

  /// Opens the thread with photo-1's signing held, then the live stream
  /// hands the same bubble (the first and only one) photo-2.
  Future<void> openThenSwap(WidgetTester t) async {
    server.signHolds[_path] = Completer<void>();
    await open(t);
    expect(server.signed, ['chat-media/$_path'], reason: 'premise');
    expect(spinner, findsOneWidget, reason: 'premise: photo-1 is signing');
    thread.push([_photoRow('m2', _path2)]);
    await settle(t);
    expect(server.signed, ['chat-media/$_path', 'chat-media/$_path2'],
        reason: 'premise: the bubble asked for photo-2');
  }

  group('GH-2 · an old signing that answers late is not this bubble\'s', () {
    testWidgets(
        'photo-2 fails to sign, then photo-1 signs: the broken mark, never '
        'photo-1', (t) async {
      server.signFails.add(_path2);
      await openThenSwap(t);
      expect(broken, findsOneWidget,
          reason: "premise: photo-2's signing failed");
      neverPhoto1(t, 'after the new signing failed');

      await release(t, _path); // photo-1's signing answers, late
      await type(t, 'a'); // any rebuild
      neverPhoto1(t, 'after the old signing answered');
      expect(broken, findsOneWidget,
          reason: 'F-4 keeps only a photo of THIS path; photo-2 has none');
      expect(signFailures(), hasLength(1), reason: 'NF-09: recorded once');
      await close(t);
    });

    testWidgets(
        'photo-1 signs while photo-2 is still signing: the spinner, never '
        'photo-1; then photo-2', (t) async {
      server.signHolds[_path2] = Completer<void>();
      await openThenSwap(t);
      await release(t, _path);
      await type(t, 'a');
      expect(spinner, findsOneWidget, reason: 'photo-2 is still signing');
      neverPhoto1(t, 'while the new path signs');

      await release(t, _path2);
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t2')));
      expect(photoShown(t), isTrue);
      neverPhoto1(t, 'once photo-2 is drawn');
      await close(t);
    });

    testWidgets(
        'photo-2 is drawn, then photo-1 signs: when photo-2 is signed again '
        'later (and that fails), photo-2 stays, never photo-1', (t) async {
      await openThenSwap(t);
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t2')),
          reason: 'premise: the new photo signed first');
      await release(t, _path); // the old signing answers after the new one
      await type(t, 'a');
      expect(drawn(t).single, contains('photo-2'));
      neverPhoto1(t, 'after the old signing answered');

      // ~50 minutes on, photo-2 is signed again (D-09), and that is held.
      server.signHolds[_path2] = Completer<void>();
      now = t0.add(const Duration(minutes: 51));
      await type(t, 'ab');
      expect(server.signed.where((s) => s.endsWith(_path2)), hasLength(2),
          reason: 'premise: photo-2 re-signed');
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t2')),
          reason: 'MS-F2: the photo this bubble shows stays while it re-signs');
      neverPhoto1(t, 'while photo-2 re-signs');

      // The re-sign fails: F-4 keeps the photo it had.
      server.signFails.add(_path2);
      await release(t, _path2);
      await type(t, 'abc');
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t2')),
          reason: 'F-4: the photo this bubble had stays');
      expect(photoShown(t), isTrue);
      neverPhoto1(t, 'after the re-sign failed');
      await close(t);
    });

    testWidgets(
        "photo-1's signing fails late: photo-2 is not marked failed, and is "
        'still signed again when it ages', (t) async {
      server.signFails
          .add(_path); // photo-1's signing will fail when it answers
      await openThenSwap(t);
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t2')),
          reason: 'premise');
      await release(t, _path);
      expect(signFailures(), hasLength(1),
          reason: "premise: photo-1's signing failed (recorded once)");

      now = t0.add(const Duration(minutes: 51));
      await type(t, 'a');
      expect(server.signed.where((s) => s.endsWith(_path2)), hasLength(2),
          reason: "THE race (GH-2): photo-1's late failure marked photo-2 as "
              'failed, and a failed bubble is not asked again on a rebuild '
              '(P-1), so its aged URL was kept (D-09)');
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t3')));
      expect(broken, findsNothing);
      neverPhoto1(t, 'at the end');
      await close(t);
    });

    testWidgets('control: no swap, photo-1 signs late and is drawn', (t) async {
      server.signHolds[_path] = Completer<void>();
      await open(t);
      expect(spinner, findsOneWidget);
      await release(t, _path);
      expect(drawn(t).single, allOf(contains('photo-1'), contains('token=t1')));
      expect(photoShown(t), isTrue);
      await close(t);
    });
  });
}
