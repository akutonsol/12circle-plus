import 'dart:async';
import 'dart:convert';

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

// Mission 24 · M23-NF-09 (whole-mission review WM-1) · a chat photo whose URL
// failed to sign.
//
// The chat keeps each photo's signed URL for ~50 minutes (M23 D-09), so a
// rebuild does not sign it again. It kept a FAILED signing the same way: a
// photo asked for during a short drop in connection stayed a broken-image
// mark for 50 minutes after the connection was back, and the failure was
// recorded nowhere. A failed signing is now not kept (the next build of the
// bubble, or the next visit, signs again) and is recorded once, as
// `ChatScreen.signMedia`, without the request's URL or any token. A
// successful signing is kept exactly as before, and everything is dropped
// when the account changes.
//
// M24 · REVIEW_P P-1: "the next build of the bubble" is a bubble drawn anew
// (recreated: scrolled far out of view and back, or the chat reopened; or
// given another path), not every rebuild of the screen. (The tests recreate
// it by inserting a row above it; the live chat adds new rows at the end and
// its list is not keyed, so an arriving row does not recreate it.) Each
// keystroke in the composer rebuilds the thread; a photo whose signing had
// failed was signed again on each one, flipping between the spinner and the
// broken mark, and sending a sign request per keystroke during a storage
// outage. A bubble now asks once for its path, and again on a rebuild only
// while what it holds is a signed URL (so D-09's ~50-minute re-sign still
// reaches a bubble already on screen).
// Tests 1-4 recreate the bubble where they used a keystroke for "the next
// build" (their keystroke premise pinned P-1); the assertions are unchanged.
//
// Harness: m23_p3_d09_chat_photo_resign_test.dart's (the real auth client;
// storage that signs, counts, and here can fail or be held; time from
// `localNow()`). MOCKED.
// HOW TO SEE IT FAIL: chat_screen.dart from mission24/impl/P/before/: one
// signing for the whole test, the broken mark stays, nothing is recorded.

const _conv = 'conv-A';
const _path = 'messages/$_conv/coach-1/photo-1.jpg';

/// Storage that signs, counting each signing. The next [failNext] signings
/// (or all of them, with [failAll]) fail: a storage 500, or with [offline] no
/// connection. [hold] keeps a signing unanswered until it completes.
class _SigningServer extends OwnedWritesPostgrest {
  final signed = <String>[];
  int failNext = 0;
  bool failAll = false;
  bool offline = false;
  Completer<void>? hold;

  void clearSigning() {
    signed.clear();
    failNext = 0;
    failAll = false;
    offline = false;
    hold = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final p = request.url.path;
    if (p.startsWith('/storage/v1/object/sign/')) {
      signed.add(p.substring('/storage/v1/object/sign/'.length));
      final n = signed.length;
      final h = hold;
      if (h != null) await h.future;
      if (failAll || failNext > 0) {
        if (failNext > 0) failNext--;
        if (offline) {
          throw http.ClientException('no connection SECRET', request.url);
        }
        return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({
              'statusCode': '500',
              'error': 'internal',
              'message': 'refused SECRET',
            }))),
            500,
            request: request,
            headers: {'content-type': 'application/json'});
      }
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'signedURL': '/object/sign/chat-media/$_path?token=t$n',
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

const _photo = {
  'id': 'm1',
  'conversation_id': _conv,
  'sender_id': 'coach-1',
  'content': '',
  'is_read': true,
  'sent_at': '2026-12-01T10:00:00Z',
  'metadata': {'media_path': _path},
};

/// A row above the photo: while it is there, the photo's bubble is the
/// second one in the list.
const _above = {
  'id': 'm0',
  'conversation_id': _conv,
  'sender_id': 'coach-1',
  'content': 'earlier',
  'is_read': true,
  'sent_at': '2026-12-01T09:00:00Z',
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
  late _Thread thread;
  final reported = <AppFailure>[];
  final t0 = DateTime(2026, 12, 8, 9);
  var now = t0;
  var redrawn = 0;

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
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    thread = _Thread();
    redrawn = 0;
    await t.pumpWidget(ProviderScope(
      overrides: [messagingServiceProvider.overrideWithValue(thread)],
      child: const MaterialApp(home: ChatScreen()),
    ));
    await settle(t);
  }

  /// Any keystroke rebuilds the thread, and with it the photo's bubble.
  Future<void> rebuild(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await settle(t);
  }

  /// The photo's bubble is drawn anew in the same open chat: a row arrives
  /// above it (it moves down the list), or that row goes (it moves back).
  Future<void> redraw(WidgetTester t) async {
    redrawn++;
    thread.push(redrawn.isOdd ? [_above, _photo] : [_photo]);
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  }

  final broken = find.byIcon(Icons.broken_image_outlined);
  Iterable<String> drawn(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url);

  testWidgets(
      'a signing that failed is not kept: the bubble drawn anew signs again '
      'and draws the photo', (t) async {
    server.failNext = 1;
    await open(t);
    expect(server.signed, ['chat-media/$_path'], reason: 'premise');
    expect(broken, findsOneWidget, reason: 'premise: the failed signing');
    expect(drawn(t), isEmpty);

    now = t0.add(const Duration(minutes: 1)); // well inside the 50 minutes
    await redraw(t);
    expect(server.signed, hasLength(2),
        reason: 'THE defect: the failed signing was kept for 50 minutes, so '
            'the photo stayed broken after the connection was back');
    expect(drawn(t).single, contains('token=t2'),
        reason: 'the fresh URL is the one drawn');
    // (The image itself cannot load in a widget test, so its errorBuilder
    // draws the broken mark again; the URL drawn is what was signed.)
    await close(t);
  });

  testWidgets(
      'a failure is recorded once, not on every new bubble, without the URL '
      'or a token', (t) async {
    server
      ..failAll = true
      ..offline = true;
    await open(t);
    await redraw(t);
    await redraw(t);
    await redraw(t);
    expect(server.signed, hasLength(4),
        reason: 'premise: each new bubble asks again (nothing failed is '
            'kept)');
    expect(broken, findsOneWidget);
    expect(signFailures(), hasLength(1),
        reason: 'THE defect: never recorded; and not once per rebuild');
    final record = signFailures().single;
    final text = '$record ${record.error} ${record.context}';
    for (final leak in [
      'http',
      'token',
      'storage/v1',
      _path,
      _conv,
      'SECRET'
    ]) {
      expect(text, isNot(contains(leak)), reason: 'the record holds "$leak"');
    }
    await close(t);
  });

  testWidgets('a storage refusal is recorded too, once', (t) async {
    server.failAll = true; // 500
    await open(t);
    await redraw(t);
    expect(server.signed, hasLength(2));
    expect(signFailures(), hasLength(1));
    expect('${signFailures().single.error}', isNot(contains('SECRET')));
    await close(t);
  });

  testWidgets(
      'control: a successful signing is kept for ~50 minutes, then signed '
      'again', (t) async {
    server.failNext = 1;
    await open(t);
    now = t0.add(const Duration(minutes: 1));
    await redraw(t); // signed at t0 + 1 min
    expect(server.signed, hasLength(2), reason: 'premise');
    now = t0.add(const Duration(minutes: 50));
    await rebuild(t, 'ab');
    expect(server.signed, hasLength(2),
        reason: '49 minutes after it was signed: kept');
    expect(drawn(t).single, contains('token=t2'));
    now = t0.add(const Duration(minutes: 52));
    await rebuild(t, 'abc');
    expect(server.signed, hasLength(3),
        reason: '51 minutes after it was signed: signed again');
    expect(drawn(t).single, contains('token=t3'));
    expect(signFailures(), hasLength(1), reason: 'the first one only');
    await close(t);
  });

  testWidgets(
      "the account changes while A's signing is out, and it fails: not "
      "recorded, nothing of A's drawn", (t) async {
    final hold = server.hold = Completer<void>();
    server.failAll = true;
    await open(t);
    expect(server.signed, hasLength(1), reason: 'premise: asked, unanswered');
    await t.runAsync(() => signInAs(memberB));
    await settle(t);
    hold.complete();
    await settle(t);
    expect(signFailures(), isEmpty,
        reason: "A's failure is not B's outage (and not recorded as one)");
    expect(drawn(t), isEmpty);
    expect(broken, findsNothing, reason: "A's thread is dropped");
    await close(t);
  });

  testWidgets(
      "control: the account changes while A's signing is out, and it "
      'succeeds: nothing of A is drawn for B', (t) async {
    final hold = server.hold = Completer<void>();
    await open(t);
    await t.runAsync(() => signInAs(memberB));
    await settle(t);
    hold.complete();
    await settle(t);
    expect(drawn(t), isEmpty);
    expect(signFailures(), isEmpty);
    await close(t);
  });

  // ── M24 · REVIEW_P P-1 ──────────────────────────────────────────────────

  final spinner = find.byType(CircularProgressIndicator);

  testWidgets(
      'no re-sign while typing: a photo whose signing failed is asked for '
      'once, and its broken mark stays put', (t) async {
    server
      ..failAll = true
      ..offline = true;
    await open(t);
    expect(server.signed, hasLength(1), reason: 'premise: asked once');
    expect(broken, findsOneWidget, reason: 'premise: the failed signing');
    expect(spinner, findsNothing, reason: 'premise');

    for (final text in ['h', 'he', 'hel', 'hell', 'hello']) {
      await t.enterText(find.byType(TextField), text);
      await t.pump(); // the keystroke's frame
      expect(spinner, findsNothing,
          reason: 'THE defect (P-1): "$text" re-signed the photo, and its '
              'bubble flipped to the spinner');
      expect(broken, findsOneWidget);
      await settle(t);
    }
    // The keyboard opening: the thread rebuilds on each inset change.
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pump();
    expect(spinner, findsNothing);
    await settle(t);
    t.view.resetViewInsets();
    await settle(t);

    expect(server.signed, hasLength(1),
        reason: 'THE defect (P-1): one sign request per keystroke');
    expect(broken, findsOneWidget);
    expect(signFailures(), hasLength(1));
    await close(t);
  });

  testWidgets(
      'a photo whose signing failed is signed again when the chat is '
      'opened again', (t) async {
    server.failNext = 1;
    await open(t);
    expect(server.signed, hasLength(1), reason: 'premise');
    expect(broken, findsOneWidget, reason: 'premise: the failed signing');
    await rebuild(t, 'a');
    expect(server.signed, hasLength(1), reason: 'premise: not on a keystroke');
    await close(t);

    await open(t);
    expect(server.signed, hasLength(2),
        reason: 'the reopened chat signs the photo again');
    expect(drawn(t).single, contains('token=t2'));
    await close(t);
  });

  testWidgets(
      'a bubble whose signing failed signs its new path when it is handed one',
      (t) async {
    server.failNext = 1;
    await open(t);
    expect(server.signed, hasLength(1), reason: 'premise');
    expect(broken, findsOneWidget, reason: 'premise: the failed signing');

    // The same bubble (the first in the list) now shows another photo.
    thread.push([
      {
        ..._photo,
        'id': 'm2',
        'metadata': {'media_path': 'messages/$_conv/coach-1/photo-2.jpg'},
      }
    ]);
    await settle(t);
    expect(
        server.signed, ['chat-media/$_path', 'chat-media/messages/$_conv/coach-1/photo-2.jpg'],
        reason: 'a new path is asked for');
    expect(drawn(t).single, contains('token=t2'));
    await close(t);
  });
}
