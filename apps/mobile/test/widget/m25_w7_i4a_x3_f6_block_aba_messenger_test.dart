import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/presentation/widgets/community_safety_sheets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W7 · I4A-X3-F6 (REVIEW_I4_X3 F6): block / unblock when the
// account goes A -> B -> A while the request is out.
//
// blockFlow / unblockFlow say their outcome only while `stillSignedIn(owner)`
// — an identity check. After A -> B -> A it passes again, but AccountScope
// disposed A's FIRST tree on the switch to B, and with it the
// ScaffoldMessenger taken before the wait: `showSnackBar` on that disposed
// messenger threw (from an un-awaited tap handler) instead of saying nothing.
// Each snack bar is now also guarded by `messenger.mounted`, as
// coach_classes_screen.dart already does. Nothing else changes: the outcome is
// still recorded exactly as before, the list refresh goes through the
// captured container as before, and no wording is added.
//
// MOCKED: CoachToolsServer (TwoMemberPostgrest's real auth) answering
// community_blocks as the database does, only the answer held, under the REAL
// AccountScope (harness of m24_i4_i4a01_unblock_after_sheet_closed_test).
// HOW TO SEE IT FAIL: community_safety_sheets.dart from
// cplus-run/mission25/impl/W7/before/ (logs/I4A-X3-F6_before.log).

const _me = memberA;
const _sam = '00000000-0000-4000-8000-000000005a12';

class _Server extends CoachToolsServer {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (u.path.endsWith('/community_blocks')) {
      final rows = tables.putIfAbsent('community_blocks', () => []);
      if (request.method == 'DELETE') {
        rows.removeWhere(
            (b) => 'eq.${b['blocked_id']}' == u.queryParameters['blocked_id']);
      } else if (request.method == 'POST') {
        final body = jsonDecode((request as http.Request).body);
        for (final r in body is List ? body : [body]) {
          final row = (r as Map).cast<String, Object?>();
          if (!rows.any((b) => b['blocked_id'] == row['blocked_id'])) {
            rows.add({...row, 'created_at': '2026-12-01T00:00:00Z'});
          }
        }
      }
    }
    return super.send(request);
  }
}

class _Host extends ConsumerWidget {
  const _Host();
  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
        body: Column(children: [
          TextButton(
              onPressed: () => openBlockedMembers(context),
              child: const Text('open blocked')),
          TextButton(
              onPressed: () => blockFlow(context, ref, _sam, 'Sam Rae'),
              child: const Text('block sam')),
        ]),
      );
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    server.tables['public_profiles'] = [
      {'id': _sam, 'first_name': 'Sam', 'last_name': 'Rae'},
    ];
    server.tables['community_blocks'] = [];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> origins() => [for (final f in reported) f.origin];
  bool isDelete(Sent s) =>
      s.table == 'community_blocks' && s.method == 'DELETE';
  bool isPost(Sent s) => s.table == 'community_blocks' && s.method == 'POST';

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(500, 1000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(_me));
    await t.pumpWidget(const AccountScope(child: MaterialApp(home: _Host())));
    await settleReal(t);
  }

  ScaffoldMessengerState messenger(WidgetTester t) =>
      t.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger));

  /// A -> B -> A: A's first tree (and its messenger) is disposed on the
  /// switch to B; A's second tree is a new one.
  Future<void> awayAndBack(WidgetTester t) async {
    final first = messenger(t);
    await switchTo(t, memberB);
    expect(first.mounted, isFalse,
        reason: "premise: A's first tree (its messenger) is gone");
    await switchTo(t, _me);
    expect(messenger(t), isNot(same(first)),
        reason: "premise: A's second tree is a new one");
    expect(messenger(t).mounted, isTrue);
  }

  /// The Blocked members sheet's Unblock, the DELETE held.
  Future<Completer<void>> unblockHeld(WidgetTester t) async {
    server.tables['community_blocks'] = [
      {
        'blocker_id': _me,
        'blocked_id': _sam,
        'created_at': '2026-12-01T00:00:00Z'
      },
    ];
    await mount(t);
    await t.tap(find.text('open blocked'));
    await settleReal(t);
    expect(find.text('Blocked members'), findsOneWidget, reason: 'premise');
    final hold = server.hold(isDelete);
    await t.tap(find.descendant(
        of: find.byType(BlockedMembersSheet), matching: find.text('Unblock')));
    await settleReal(t);
    expect(server.writes.where(isDelete).map((s) => s.who), [_me],
        reason: 'premise: the unblock was sent, as A');
    return hold;
  }

  /// Block Sam Rae confirmed, the POST held.
  Future<Completer<void>> blockHeld(WidgetTester t) async {
    await mount(t);
    await t.tap(find.text('block sam'));
    await settleReal(t);
    expect(find.text('Block Sam Rae?'), findsOneWidget, reason: 'premise');
    final hold = server.hold(isPost);
    await t.tap(find.text('Block'));
    await settleReal(t);
    expect(server.writes.where(isPost).map((s) => s.who), [_me],
        reason: 'premise: the block was sent, as A');
    return hold;
  }

  group('unblock', () {
    testWidgets(
        'THE defect: it lands after A -> B -> A: nothing is thrown, nothing '
        'recorded', (t) async {
      final hold = await unblockHeld(t);
      await awayAndBack(t);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "I4A-X3-F6: the snack bar went to A's disposed messenger");
      expect(origins(), isEmpty);
      expect(server.tables['community_blocks'], isEmpty,
          reason: 'premise: the unblock went through');
      await unmountAll(t);
    });

    testWidgets(
        'THE defect: refused after A -> B -> A: recorded once, nothing '
        'thrown', (t) async {
      server.failing = isDelete;
      final hold = await unblockHeld(t);
      await awayAndBack(t);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "I4A-X3-F6: the failure was said through A's disposed "
              'messenger');
      expect(origins(), ['community.unblock'],
          reason: 'the failure is still recorded, once');
      await unmountAll(t);
    });
  });

  group('block', () {
    testWidgets(
        'THE defect: it lands after A -> B -> A: nothing is thrown, nothing '
        'recorded', (t) async {
      final hold = await blockHeld(t);
      await awayAndBack(t);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "I4A-X3-F6: the snack bar went to A's disposed messenger");
      expect(origins(), isEmpty);
      expect(server.tables['community_blocks']!.map((b) => b['blocked_id']),
          [_sam],
          reason: 'premise: the block went through');
      await unmountAll(t);
    });

    testWidgets(
        'THE defect: refused after A -> B -> A: recorded once, nothing '
        'thrown', (t) async {
      server.failing = isPost;
      final hold = await blockHeld(t);
      await awayAndBack(t);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "I4A-X3-F6: the failure was said through A's disposed "
              'messenger');
      expect(origins(), ['community.block'],
          reason: 'the failure is still recorded, once');
      await unmountAll(t);
    });

    testWidgets('CONTROL: with the page open it is still said', (t) async {
      final hold = await blockHeld(t);
      hold.complete();
      await settleReal(t);
      expect(find.text('Sam Rae is blocked.'), findsOneWidget);
      expect(origins(), isEmpty);
      await unmountAll(t);
    });
  });
}
