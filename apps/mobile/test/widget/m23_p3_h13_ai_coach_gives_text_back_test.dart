import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/ai_coach/domain/coach_surface.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:circle_fitness/features/ai_coach/presentation/widgets/coach_surface_tabs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · H-13 (category-1 part) · the AI coach dropped the typed
// message when the send failed.
//
// `_send` cleared the composer before the request; on a failure the member
// saw "Sorry, I'm having trouble connecting…" and their message was gone —
// to be typed again. The text is now given back on failure, unless the
// member has already started typing something else meanwhile — the pattern
// the coach chat already uses (chat_screen.dart, "Give the text back…").
// The error bubble is unchanged. The clock-based history split (the rest of
// H-13) is UNCONFIRMED and out of scope.
//
// MOCKED: RowCheckingPostgrest (empty reads, a seeded signed-in member) and a
// scripted `ai-coach` function (status, optionally held in flight).
// HOW TO SEE IT FAIL: remove the give-back from `_send`'s catch — the
// composer is empty after a failed send.

const _uid = '00000000-0000-4000-8000-0000000a2313';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  int chatStatus = 500;
  Completer<void>? chatGate;
  int chats = 0;

  @override
  void reset() {
    super.reset();
    chatStatus = 500;
    chatGate = null;
    chats = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    // Exactly `ai-coach`: the coaching cards call `ai-coaching-engine`.
    if (path.contains('/functions/v1/') &&
        request.url.pathSegments.last == 'ai-coach') {
      chats++;
      if (chatGate != null) await chatGate!.future;
      return _answer(
          chatStatus == 200
              ? {'reply': 'Here is a plan.'}
              : {'error': 'unavailable'},
          chatStatus,
          request);
    }
    if (path.contains('/functions/v1/')) {
      return _answer({'error': 'unavailable'}, 500, request);
    }
    return super.send(request);
  }

  http.StreamedResponse _answer(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  Future<void> openConversation(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: AICoachScreen())));
    await t.tap(find.byKey(coachTabTargetKey(CoachSurface.conversation)));
    await pumpUntil(t, () => find.byType(TextField).evaluate().isNotEmpty,
        what: 'the composer');
  }

  Future<void> drain(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  String composer(WidgetTester t) =>
      t.widget<TextField>(find.byType(TextField)).controller!.text;

  Future<void> sendText(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await t.tap(find.byIcon(Icons.send_rounded));
    await t.pump();
  }

  bool failureSaid() =>
      find.textContaining('having trouble connecting').evaluate().isNotEmpty;

  testWidgets('a failed send gives the typed text back', (t) async {
    await openConversation(t);
    await sendText(t, 'How much protein after legs?');
    await pumpUntil(t, failureSaid, what: 'the failure bubble');
    expect(server.chats, 1);
    expect(composer(t), 'How much protein after legs?',
        reason: 'THE defect: the message was gone after a failed send');
    final sel =
        t.widget<TextField>(find.byType(TextField)).controller!.selection;
    expect(sel.isCollapsed && sel.baseOffset == 28, isTrue,
        reason: 'the caret is at the end, as in the coach chat');
    await drain(t);
  });

  testWidgets(
      'a failed send does not overwrite what the member started typing '
      'meanwhile', (t) async {
    server.chatGate = Completer<void>();
    await openConversation(t);
    await sendText(t, 'First question');
    await pumpUntil(t, () => server.chats == 1, what: 'the send in flight');
    expect(composer(t), isEmpty, reason: 'cleared while it is sent');
    await t.enterText(find.byType(TextField), 'Second thought');
    server.chatGate!.complete();
    await pumpUntil(t, failureSaid, what: 'the failure bubble');
    expect(composer(t), 'Second thought');
    await drain(t);
  });

  testWidgets('control: a send that is answered leaves the composer empty',
      (t) async {
    server.chatStatus = 200;
    await openConversation(t);
    await sendText(t, 'How much protein after legs?');
    await pumpUntil(t, () => find.text('Here is a plan.').evaluate().isNotEmpty,
        what: 'the reply');
    expect(composer(t), isEmpty);
    expect(failureSaid(), isFalse);
    await drain(t);
  });
}
