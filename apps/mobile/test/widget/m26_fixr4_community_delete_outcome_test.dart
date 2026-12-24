import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/presentation/widgets/community_safety_sheets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FIXR4 · R4A-2 (also REVIEW_FOLLOW3 F3): deleting one's own post
// or comment said its outcome through a messenger taken before the wait. After
// an account change that messenger had gone: saying "deleted" threw, a delete
// that worked was recorded as failed, and saying the failure threw unhandled.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the RPC is
// held).
// HOW TO SEE IT FAIL: community_safety_sheets.dart from
// cplus-run/mission26/impl/FIXR4/before/ (logs/FF_all.log).

CommunityPost _post() => CommunityPost(
      id: 'p1',
      userId: memberA,
      userName: 'Alma',
      userRole: 'client',
      content: 'Hello',
      type: PostType.values.first,
      imageUrls: const [],
      reactions: const [],
      comments: const [],
      createdAt: DateTime.utc(2026, 11, 1),
    );

class _App extends StatelessWidget {
  const _App();

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => Column(children: [
              TextButton(
                  onPressed: () => showPostActions(context, ref, _post()),
                  child: const Text('post menu')),
              TextButton(
                  onPressed: () => showCommentActions(
                      context,
                      ref,
                      _post(),
                      PostComment(
                          id: 'c1',
                          userId: memberA,
                          userName: 'Alma',
                          content: 'Well',
                          createdAt: DateTime.utc(2026, 11, 1),
                          likes: 0)),
                  child: const Text('comment menu')),
            ]),
          ),
        ),
      );
}

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  bool rpc(Sent s) => s.table == 'delete_own_community_content';
  int recorded() =>
      reported.where((f) => f.origin == 'community.delete').length;

  Future<Completer<void>> deleteOut(WidgetTester t, String what,
      {bool fails = false, bool scoped = true}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 1200);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(scoped
        ? const AccountScope(child: _App())
        : const ProviderScope(child: _App()));
    await settleReal(t);
    if (fails) server.failing = rpc;
    final held = server.hold(rpc);
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    await t.tap(find.text('$what menu'));
    await settleReal(t, rounds: 8);
    await t.tap(find.text('Delete $what'));
    await settleReal(t, rounds: 8);
    await t.tap(find.text('Delete'));
    await pumpUntil(t, () => server.log.any(rpc), what: 'the delete is out');
    await settleReal(t, rounds: 8);
    expect(server.log.where(rpc).single.who, memberA, reason: 'premise');
    return held;
  }

  Future<void> answer(WidgetTester t, Completer<void> held) async {
    held.complete();
    await settleReal(t, rounds: 14);
  }

  for (final what in ['post', 'comment']) {
    final done = what == 'post' ? 'Post deleted.' : 'Comment deleted.';

    testWidgets('control: no switch, a $what: said', (t) async {
      final held = await deleteOut(t, what);
      await answer(t, held);
      expect(find.text(done), findsOneWidget);
      expect(recorded(), 0);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    for (final back in [false, true]) {
      final who = back ? 'A -> B -> A' : 'A -> B';
      testWidgets(
          'THE defect: $who while a $what delete is out that then works: '
          'nothing thrown, said or recorded as failed', (t) async {
        final held = await deleteOut(t, what);
        await switchTo(t, memberB);
        if (back) await switchTo(t, memberA);
        await answer(t, held);
        expect(t.takeException(), isNull, reason: 'THE defect (R4A-2)');
        expect(recorded(), 0,
            reason: 'a delete that worked was recorded as failed');
        expect(find.byType(SnackBar), findsNothing);
        await unmountAll(t);
      });

      testWidgets(
          'THE defect: $who while a $what delete is out that then fails: '
          'recorded once, nothing thrown or said', (t) async {
        final held = await deleteOut(t, what, fails: true);
        await switchTo(t, memberB);
        if (back) await switchTo(t, memberA);
        await answer(t, held);
        expect(t.takeException(), isNull, reason: 'THE defect (R4A-2)');
        expect(recorded(), 1);
        expect(find.byType(SnackBar), findsNothing);
        await unmountAll(t);
      });
    }

    testWidgets('control: no switch, a failed $what delete: said', (t) async {
      final held = await deleteOut(t, what, fails: true);
      await answer(t, held);
      expect(find.textContaining('delete that $what'), findsOneWidget);
      expect(recorded(), 1);
      await unmountAll(t);
    });
  }

  // Without an AccountScope the page and its messenger stay: the account check
  // alone keeps the outcome from B.
  for (final fails in [false, true]) {
    testWidgets(
        'the page stays through A -> B, the delete then '
        '${fails ? 'fails' : 'works'}: nothing is said to B', (t) async {
      final held = await deleteOut(t, 'post', fails: fails, scoped: false);
      await switchTo(t, memberB);
      await answer(t, held);
      expect(find.byType(SnackBar), findsNothing);
      expect(recorded(), fails ? 1 : 0);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  }
}
