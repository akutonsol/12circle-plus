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

// Mission 24 · Item 3 · batch GH (chat photos), on chat_screen.dart's photo
// signing (M23 D-09, M24 NF-09 and P-1 are kept as they are):
//
// · M23-MS-F3: the age of a signed URL was `now - signedAt`. With the device
//   clock set back, that age is negative, so it read as "fresh" until the
//   clock caught up again, and an expired URL was kept. A negative age is
//   now not fresh: the photo is signed again.
// · M23-MS-F2: every ~50 minutes the screen signs a visible photo again (D-09).
//   While that signing was out the bubble showed its spinner, and while the
//   new URL downloaded the image's loading spinner, in place of the photo it
//   was already showing. The photo it showed now stays until the new one is
//   ready.
// · REVIEW_P2 F-4: if that re-sign FAILED, a photo that was on screen (its old
//   URL still valid for ~10 more minutes) became the broken-image mark. It now
//   keeps the photo it had; the failure is still recorded once (NF-09).
// · REVIEW_P2 F-3: a bubble whose signing failed asked again only when it was
//   recreated (P-1), and the live chat rarely recreates one. It now asks again
//   once each time the live stream delivers (a server event), never on a
//   keystroke (P-1's "no re-sign while typing" is kept).
//
// Harness: m24_nf09_chat_photo_failed_sign_not_cached_test.dart's (the real
// auth client; storage that signs, counts, and can fail or be held; time from
// `localNow()`), plus an image client so a signed URL's photo actually loads
// (`debugNetworkImageHttpClientProvider`), and can be held mid-download.
// MOCKED.
// HOW TO SEE IT FAIL: chat_screen.dart from mission24/impl/I3_GH/before/.

const _conv = 'conv-A';
const _path = 'messages/$_conv/coach-1/photo-1.jpg';
const _path2 = 'messages/$_conv/coach-1/photo-2.jpg';

/// A 1x1 PNG.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAABmJLR0QA/wD/AP+gvaeTAAAA'
    'CXBIWXMAAAsTAAALEwEAmpwYAAAAB3RJTUUH5gMQFwcdLl4wmwAAAAtJREFUCNdjYAACAAAF'
    'AAHiJgWbAAAAAElFTkSuQmCC');

/// Storage that signs, counting each signing; the URL carries the path and
/// the count. With [failAll] every signing fails (a storage 500), with
/// [offline] it never reaches storage. [hold] keeps a signing unanswered.
class _SigningServer extends OwnedWritesPostgrest {
  final signed = <String>[];
  bool failAll = false;
  bool offline = false;
  int failNext = 0;
  Completer<void>? hold;

  void clearSigning() {
    signed.clear();
    failAll = false;
    offline = false;
    failNext = 0;
    hold = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final p = request.url.path;
    if (p.startsWith('/storage/v1/object/sign/')) {
      final object = p.substring('/storage/v1/object/sign/'.length);
      signed.add(object);
      final n = signed.length;
      final h = hold;
      if (h != null) await h.future;
      if (failAll || failNext > 0) {
        if (failNext > 0) failNext--;
        if (offline) {
          throw http.ClientException('no connection', request.url);
        }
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

/// Serves every image URL as [_png]. A URL containing a [slow] key sends half
/// its bytes, then waits for that key's completer.
class _ImageClient extends Fake implements HttpClient {
  final asked = <String>[];
  final slow = <String, Completer<void>>{};

  @override
  bool autoUncompress = false;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    asked.add('$url');
    Completer<void>? wait;
    for (final e in slow.entries) {
      if ('$url'.contains(e.key)) wait = e.value;
    }
    return _ImageRequest(wait);
  }
}

class _ImageRequest extends Fake implements HttpClientRequest {
  _ImageRequest(this.wait);
  final Completer<void>? wait;

  @override
  Future<HttpClientResponse> close() async => _ImageResponse(wait);
}

class _ImageResponse extends Fake implements HttpClientResponse {
  _ImageResponse(this.wait);
  final Completer<void>? wait;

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
    final out = StreamController<List<int>>();
    final w = wait;
    if (w == null) {
      out
        ..add(_png)
        ..close();
    } else {
      final half = _png.length ~/ 2;
      out.add(_png.sublist(0, half));
      w.future.then((_) {
        out
          ..add(_png.sublist(half))
          ..close();
      });
    }
    return out.stream.listen(onData,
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

  Future<void> close(WidgetTester t) async {
    for (final c in images.slow.values) {
      if (!c.isCompleted) c.complete();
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

  /// The photo's pixels are on screen (not an empty image, a spinner or the
  /// broken mark).
  bool photoShown(WidgetTester t) =>
      t.widgetList<RawImage>(find.byType(RawImage)).any((r) => r.image != null);

  // ── M23-MS-F3 ───────────────────────────────────────────────────────────

  group('MS-F3 · the clock set back', () {
    testWidgets(
        'a URL signed "later" than now (the clock went back) is signed again',
        (t) async {
      await open(t);
      expect(server.signed, ['chat-media/$_path'], reason: 'premise');
      expect(drawn(t).single, contains('token=t1'));

      now = t0.subtract(const Duration(hours: 2)); // the clock is set back
      await type(t, 'a');
      expect(server.signed, hasLength(2),
          reason: 'THE defect (MS-F3): a negative age read as fresh, so the '
              'URL signed two hours "later" was kept until the clock caught '
              'up, long after it expired');
      expect(drawn(t).single, contains('token=t2'));

      // Counted from the new signing: 49 minutes later it is still fresh.
      now = t0.subtract(const Duration(hours: 2) - const Duration(minutes: 49));
      await type(t, 'ab');
      expect(server.signed, hasLength(2),
          reason: 'not signed on every rebuild once the age is positive');
      await close(t);
    });

    testWidgets('control: the clock unchanged, a rebuild reuses the URL',
        (t) async {
      await open(t);
      await type(t, 'a');
      await type(t, 'ab');
      expect(server.signed, hasLength(1));
      await close(t);
    });
  });

  // ── M23-MS-F2 ───────────────────────────────────────────────────────────

  group('MS-F2 · the photo stays on screen while it is signed again', () {
    testWidgets('while the ~50-minute re-sign is out, the photo is shown',
        (t) async {
      await open(t);
      expect(photoShown(t), isTrue, reason: 'premise: the photo is drawn');
      expect(spinner, findsNothing, reason: 'premise');

      final hold = server.hold = Completer<void>();
      now = t0.add(const Duration(minutes: 51));
      await type(t, 'a');
      expect(server.signed, hasLength(2), reason: 'premise: re-sign asked');
      expect(spinner, findsNothing,
          reason: 'THE defect (MS-F2): the bubble swapped its photo for the '
              'spinner while the new URL was signed');
      expect(drawn(t).single, contains('token=t1'), reason: 'the photo it had');
      expect(photoShown(t), isTrue);

      hold.complete();
      await settle(t);
      expect(drawn(t).single, contains('token=t2'),
          reason: 'then the fresh URL is the one drawn (D-09)');
      expect(spinner, findsNothing);
      expect(photoShown(t), isTrue);
      await close(t);
    });

    testWidgets('while the fresh URL downloads, the photo is still shown',
        (t) async {
      await open(t);
      expect(photoShown(t), isTrue, reason: 'premise: the photo is drawn');
      final download = images.slow['token=t2'] = Completer<void>();

      now = t0.add(const Duration(minutes: 51));
      await type(t, 'a');
      expect(drawn(t).single, contains('token=t2'),
          reason: 'premise: re-signed, and the new URL is being loaded');
      expect(images.asked.where((u) => u.contains('token=t2')), hasLength(1),
          reason: 'premise: its download has started');
      expect(spinner, findsNothing,
          reason: "THE defect (MS-F2): the image's loading spinner replaced "
              'the photo while the new URL downloaded');
      expect(photoShown(t), isTrue,
          reason: 'the photo already loaded stays drawn');

      download.complete();
      await settle(t);
      expect(spinner, findsNothing);
      expect(photoShown(t), isTrue);
      await close(t);
    });

    testWidgets(
        'control: a photo not drawn yet shows the spinner while it is '
        'signed, and while it downloads', (t) async {
      final hold = server.hold = Completer<void>();
      await open(t);
      expect(spinner, findsOneWidget, reason: 'nothing to show yet');
      expect(drawn(t), isEmpty);
      final download = images.slow['token=t1'] = Completer<void>();
      hold.complete();
      await settle(t);
      expect(drawn(t).single, contains('token=t1'));
      expect(spinner, findsOneWidget, reason: 'its first download');
      download.complete();
      await settle(t);
      expect(spinner, findsNothing);
      expect(photoShown(t), isTrue);
      await close(t);
    });

    testWidgets(
        'control: a bubble handed another photo does not show the previous '
        'one while the new one is signed', (t) async {
      await open(t);
      expect(photoShown(t), isTrue, reason: 'premise');
      final hold = server.hold = Completer<void>();
      // The same bubble (the first in the list) now shows another photo.
      thread.push([_photoRow('m2', _path2)]);
      await settle(t);
      expect(server.signed, ['chat-media/$_path', 'chat-media/$_path2'],
          reason: 'premise: the new path is asked for');
      expect(drawn(t), isEmpty, reason: 'photo-1 is not photo-2');
      expect(spinner, findsOneWidget);
      hold.complete();
      await settle(t);
      expect(drawn(t).single, allOf(contains('photo-2'), contains('token=t2')));
      await close(t);
    });
  });

  // ── REVIEW_P2 F-4 ───────────────────────────────────────────────────────

  group('P2 F-4 · a re-sign that fails', () {
    testWidgets('keeps the photo that was shown, and is recorded once',
        (t) async {
      await open(t);
      expect(photoShown(t), isTrue, reason: 'premise: the photo is drawn');

      server
        ..failAll = true
        ..offline = true;
      now = t0.add(const Duration(minutes: 51));
      await type(t, 'a');
      expect(server.signed, hasLength(2), reason: 'premise: re-sign asked');
      expect(broken, findsNothing,
          reason: 'THE defect (F-4): a working photo, whose URL was still '
              'valid, became the broken-image mark when its re-sign failed');
      expect(drawn(t).single, contains('token=t1'),
          reason: 'the photo it had stays');
      expect(photoShown(t), isTrue);
      expect(signFailures(), hasLength(1), reason: 'NF-09: recorded once');

      // P-1: typing does not sign it again.
      await type(t, 'ab');
      await type(t, 'abc');
      expect(server.signed, hasLength(2),
          reason: 'P-1: no re-sign while typing');
      expect(photoShown(t), isTrue);
      await close(t);
    });

    testWidgets('control: a first signing that fails is the broken mark',
        (t) async {
      server.failAll = true;
      await open(t);
      expect(broken, findsOneWidget);
      expect(drawn(t), isEmpty);
      expect(spinner, findsNothing);
      await close(t);
    });
  });

  // ── REVIEW_P2 F-3 ───────────────────────────────────────────────────────

  group('P2 F-3 · a failed photo is asked for again on a live delivery', () {
    testWidgets(
        'the live stream delivers: a photo whose signing failed signs again '
        'and is drawn', (t) async {
      server.failNext = 1;
      await open(t);
      expect(server.signed, hasLength(1), reason: 'premise');
      expect(broken, findsOneWidget, reason: 'premise: the failed signing');

      // The same rows, delivered by the live stream: the bubble is not
      // recreated (same index, same path).
      thread.push([_photoRow('m1', _path)]);
      await settle(t);
      expect(server.signed, hasLength(2),
          reason: 'THE defect (F-3): only a recreated bubble asked again, '
              'and the live chat rarely recreates one');
      expect(drawn(t).single, contains('token=t2'));
      expect(photoShown(t), isTrue);
      await close(t);
    });

    testWidgets('once per delivery, never per keystroke; recorded once',
        (t) async {
      server
        ..failAll = true
        ..offline = true;
      await open(t);
      expect(server.signed, hasLength(1), reason: 'premise');
      thread.push([_photoRow('m1', _path)]);
      await settle(t);
      expect(server.signed, hasLength(2), reason: 'one delivery, one ask');
      for (final text in ['h', 'he', 'hel']) {
        await t.enterText(find.byType(TextField), text);
        await t.pump();
        expect(spinner, findsNothing,
            reason: 'P-1: "$text" does not sign it again');
        await settle(t);
      }
      expect(server.signed, hasLength(2), reason: 'P-1: not on a keystroke');
      thread.push([_photoRow('m1', _path)]);
      await settle(t);
      expect(server.signed, hasLength(3), reason: 'the next delivery');
      expect(broken, findsOneWidget);
      expect(signFailures(), hasLength(1));
      await close(t);
    });

    testWidgets('control: a delivery does not sign a fresh photo again',
        (t) async {
      await open(t);
      for (var i = 0; i < 3; i++) {
        thread.push([_photoRow('m1', _path)]);
        await settle(t);
      }
      expect(server.signed, hasLength(1));
      expect(photoShown(t), isTrue);
      await close(t);
    });
  });
}
