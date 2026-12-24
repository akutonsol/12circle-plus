import 'dart:async';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:circle_fitness/features/messaging/presentation/messaging_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// Mission 17 · UX-18 · Messages and a chat at large text.
//
// Found by a fit-matrix sweep of the messaging screens:
//  * THE CHAT HAD NO ROOM FOR ITS MESSAGES. The header's name and the
//    composer's hint ("Message <full name>...", in a field of unlimited lines)
//    both wrapped without limit, and the composer grew without limit as a
//    member typed. At a phone's real height they took the whole screen: from
//    2x on 320–360 dp, and at 3x on every phone, the thread was 0 dp tall and
//    not one message could be seen.
//  * The inbox's name / time row overflowed at 3x on 320 dp.
// The name now takes at most two lines and the hint one (both end "…"; a
// screen reader still reads them whole); the composer grows to 5 lines (3
// above 1.3x) and then scrolls; a conversation's time goes under the name
// when it needs more than 35% of the row. Nothing is shrunk.
//
// Harness: member A signed in over the owned-rows PostgREST
// (two_member_postgrest); the inbox's conversations and the chat's messaging
// service are overridden. MOCKED.
// HOW TO SEE IT FAIL: chat_screen.dart and messaging_screen.dart from
// cplus-run/mission17/before_copies/ux18/ (failfirst/m17_ux18_prefix.log).

const _conv = 'conv-m17-fit';
const _coach = 'coach-m17-fit';
const _newest = 'Good. Same weight on Thursday.';

class _Service extends Fake implements MessagingService {
  final stream = StreamController<List<Map<String, dynamic>>>.broadcast();
  List<Map<String, dynamic>> history = const [];
  @override
  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async =>
      history;
  @override
  Future<void> markAsRead(String conversationId) async {}
  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String conversationId) =>
      stream.stream;
}

Map<String, dynamic> _row(String sender, String content, int minute) => {
      'id': 'srv-$minute',
      'conversation_id': _conv,
      'sender_id': sender,
      'content': content,
      'is_read': true,
      'sent_at': DateTime.now()
          .toUtc()
          .subtract(Duration(minutes: 60 - minute))
          .toIso8601String(),
    };

Map<String, dynamic> _participant(String first, String last) => {
      'id': _coach,
      'first_name': first,
      'last_name': last,
      'role': 'coach',
    };

void main() {
  final server = OwnedRowsPostgrest();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
    await t.runAsync(() => settled(server));
    await t.pump(const Duration(minutes: 2));
  }

  // ── The inbox ──

  Future<void> openInbox(WidgetTester t) async {
    final c = ProviderContainer(overrides: [
      currentUserProfileProvider
          .overrideWith((ref) async => {'id': memberA, 'role': 'client'}),
      conversationsProvider.overrideWith((ref) async => [
            {
              'id': _conv,
              'participant':
                  _participant('Alexandria-Josephine', 'Okonkwo-Barrington'),
              'last_message':
                  'Great session today — keep the tempo slow on the way down.',
              'last_message_at': DateTime.now()
                  .toUtc()
                  .subtract(const Duration(hours: 3))
                  .toIso8601String(),
            },
          ]),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: MessagingScreen())));
    await settledFrames(t, server, step: const Duration(milliseconds: 50));
  }

  Finder inbox() => find.byType(MessagingScreen);

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: the inbox fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 3, s);
        await openInbox(t);
        expect(find.text('3h ago'), findsOneWidget,
            reason: 'premise: the conversation is listed');
        expect(overflowsIn(t, seen, inbox()), isEmpty,
            reason: "THE defect: the name / time row overflowed");
        final time = t.getRect(find.text('3h ago'));
        expect(time.right, lessThanOrEqualTo(w + 0.5), reason: 'time whole');
        expectTextNotShrunk(t, inbox(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, inbox());
        await close(t);
      });
    }
  }

  testWidgets('control: at 1x on 390 dp the time is beside the name',
      (t) async {
    fitWindow(t, 390, 844, 1.0);
    await openInbox(t);
    final name =
        t.getRect(find.text('Alexandria-Josephine Okonkwo-Barrington'));
    final time = t.getRect(find.text('3h ago'));
    expect(time.left, greaterThanOrEqualTo(name.right - 0.5));
    expect(time.top, lessThan(name.bottom), reason: 'on the same row');
    await close(t);
  });

  // ── A chat ──

  late _Service svc;

  Future<void> openChat(WidgetTester t,
      {String first = 'Alexandria-Josephine',
      String last = 'Okonkwo-Barrington'}) async {
    svc = _Service()
      ..history = [
        _row(_coach, 'How did the squats feel today?', 1),
        _row(memberA,
            'Heavy on the last set, but I kept the depth all the way.', 2),
        _row(_coach, _newest, 3),
      ];
    addTearDown(() => unawaited(svc.stream.close()));
    final c = ProviderContainer(
        overrides: [messagingServiceProvider.overrideWithValue(svc)]);
    addTearDown(c.dispose);
    c.read(selectedConversationProvider.notifier).state = {
      'id': _conv,
      'participant': _participant(first, last),
    };
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: ChatScreen())));
    for (var i = 0; i < 10; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Finder chat() => find.byType(ChatScreen);
  Finder thread() =>
      find.descendant(of: chat(), matching: find.byType(ListView));

  /// The thread's height on screen.
  double threadHeight(WidgetTester t) =>
      thread().evaluate().isEmpty ? 0 : t.getRect(thread()).height;

  // At the phone's REAL height: the header, the thread and the composer
  // share one screen.
  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets(
          '$w dp at ${s}x: the chat fits and its newest message is seen',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await openChat(t);
        expect(threadHeight(t), greaterThanOrEqualTo(h * 0.35),
            reason: 'THE defect: the thread had no room (0 dp from 2x)');
        final newest = find.text(_newest);
        expect(newest, findsOneWidget,
            reason: 'THE defect: no message could be seen');
        final r = t.getRect(newest);
        final list = t.getRect(thread());
        expect(r.top, lessThan(list.bottom), reason: 'newest message in view');
        expect(r.bottom, greaterThan(list.top), reason: 'newest in view');
        expect(overflowsIn(t, seen, chat()), isEmpty);
        expectTextNotShrunk(t, chat(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, chat());
        await close(t);
      });
    }
  }

  testWidgets(
      'a long draft at 320 dp, 3x: the composer stops growing, '
      'the thread keeps room and Send stays on screen', (t) async {
    final seen = recordOverflows();
    fitWindow(t, 320, 568, 3.0);
    await openChat(t, first: 'Nadia', last: 'Rahman');
    await t.enterText(find.byType(TextField),
        List.filled(12, 'This is a long draft about my week.').join(' '));
    await t.pump();
    expect(threadHeight(t), greaterThanOrEqualTo(568 * 0.2),
        reason: 'THE defect: the composer grew over the thread');
    final send = t.getRect(find.bySemanticsLabel('Send'));
    expect(send.bottom, lessThanOrEqualTo(568.5), reason: 'Send on screen');
    expect(overflowsIn(t, seen, chat()), isEmpty);
    await close(t);
  });

  testWidgets(
      'control: at 1x on 390 dp a short name is whole on one line, '
      'between Back and Book a call', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await openChat(t, first: 'Nadia', last: 'Rahman');
    final name =
        find.descendant(of: chat(), matching: find.text('Nadia Rahman'));
    expectWholeOnOneLine(t, name);
    final back = t.getRect(find.bySemanticsLabel('Back'));
    final book = t.getRect(find.bySemanticsLabel('Book a call'));
    final r = t.getRect(name);
    expect(r.left, greaterThan(back.right));
    expect(r.right, lessThan(book.left));
    await close(t);
  });
}
