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

// Mission 24 · Item 4 · batch X1 · I4A-01 (REVIEW_I4_ASYNC): an unblock (or a
// block) that went through is not reported as failed because the sheet (or
// page) that started it closed while it was on its way.
//
// unblockFlow ran `ref.invalidate(blockedMembersProvider)` with the Blocked
// members sheet's `ref`, after the await and inside the write's try. Closing
// the sheet mid-request disposed that `ref`, so the invalidate threw
// ("Cannot use ref after the widget was disposed"): the catch recorded
// `community.unblock` and told the member "Couldn't unblock Sam Rae…" for an
// unblock the server had made, and blockedMembersProvider (kept alive) was
// never refreshed, so the reopened sheet still listed Sam as blocked while
// Sam's posts came back to the feed. blockFlow had the same shape (the post
// card's or the screen's `ref`).
//
// The fix is M19 SA-7(b)'s (personal_info_screen.dart): the ProviderScope's
// container is taken before the await and the refresh goes through it, after
// the write's try. It is guarded by stillSignedIn: an account change
// (AccountScope) disposes that container and its tree, and the outcome is the
// member's who left. No wording changed.
//
// MOCKED: CoachToolsServer (TwoMemberPostgrest's real auth) answering
// community_blocks as the database does (a DELETE removes the row, a POST adds
// it, when the request ARRIVES; only the answer is held), under the REAL
// AccountScope.
// HOW TO SEE IT FAIL: community_safety_sheets.dart from
// cplus-run/mission24/impl/I4_X1/before/.

const _me = memberA;
const _sam = '00000000-0000-4000-8000-000000005a11';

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
              onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const _BlockPage())),
              child: const Text('go')),
        ]),
      );
}

/// Stands in for the post card / the Members tab: a Consumer whose `ref` goes
/// with its page.
class _BlockPage extends ConsumerWidget {
  const _BlockPage();
  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
        body: TextButton(
            onPressed: () => blockFlow(context, ref, _sam, 'Sam Rae'),
            child: const Text('block sam')),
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
  int blockReads() =>
      server.to('community_blocks').where((s) => s.method == 'GET').length;

  Finder inSheet(Finder f) =>
      find.descendant(of: find.byType(BlockedMembersSheet), matching: f);

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(500, 1000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(_me));
    await t.pumpWidget(const AccountScope(child: MaterialApp(home: _Host())));
    await settleReal(t);
  }

  Future<void> openSheet(WidgetTester t) async {
    await t.tap(find.text('open blocked'));
    await settleReal(t);
    expect(find.text('Blocked members'), findsOneWidget, reason: 'premise');
  }

  /// Drags nothing, taps the barrier: the member closes the sheet.
  Future<void> closeSheet(WidgetTester t) async {
    await t.tapAt(const Offset(250, 20));
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    expect(find.byType(BlockedMembersSheet), findsNothing,
        reason: 'premise: the sheet is gone');
  }

  group('unblock', () {
    setUp(() {
      server.tables['community_blocks'] = [
        {
          'blocker_id': _me,
          'blocked_id': _sam,
          'created_at': '2026-12-01T00:00:00Z'
        },
      ];
    });

    testWidgets(
        'THE defect: the sheet is closed while the unblock is out; it lands: '
        'no false "Couldn\'t unblock", nothing recorded, the list refreshed',
        (t) async {
      await mount(t);
      await openSheet(t);
      expect(inSheet(find.text('Sam Rae')), findsOneWidget, reason: 'premise');
      final hold = server.hold(isDelete);
      await t.tap(inSheet(find.text('Unblock')));
      await settleReal(t);
      expect(server.writes.where(isDelete).map((s) => s.who), [_me],
          reason: 'premise: the unblock was sent, as me');
      await closeSheet(t);

      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(find.textContaining("Couldn't unblock"), findsNothing,
          reason: 'THE defect: a successful unblock was reported as failed');
      expect(find.text('Sam Rae is unblocked.'), findsOneWidget);
      expect(origins(), isEmpty,
          reason: 'THE defect: community.unblock recorded for a success');

      final reads = blockReads();
      await openSheet(t);
      expect(blockReads(), reads + 1,
          reason: 'THE defect: the list was not refreshed (served from cache)');
      expect(inSheet(find.text('Sam Rae')), findsNothing,
          reason: 'THE defect: Sam still listed as blocked');
      expect(inSheet(find.text("You haven't blocked anyone.")), findsOneWidget);
      await unmountAll(t);
    });

    testWidgets(
        'the account changes (AccountScope disposes the tree) while the '
        'unblock is out: nothing throws, nothing is recorded, and nothing is '
        "said to the next account", (t) async {
      await mount(t);
      await openSheet(t);
      final hold = server.hold(isDelete);
      await t.tap(inSheet(find.text('Unblock')));
      await settleReal(t);
      expect(server.writes.where(isDelete).map((s) => s.who), [_me],
          reason: 'premise');
      await switchTo(t, memberB);
      expect(find.byType(BlockedMembersSheet), findsNothing,
          reason: "premise: A's tree is gone");

      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "the refresh must not reach A's disposed container");
      expect(origins(), isEmpty);
      expect(find.textContaining('Sam Rae'), findsNothing,
          reason: "A's outcome is not B's to read");
      await unmountAll(t);
    });

    testWidgets(
        'control: the sheet stays open: the unblock is said and the list '
        'refreshes in place', (t) async {
      await mount(t);
      await openSheet(t);
      await t.tap(inSheet(find.text('Unblock')));
      await settleReal(t);
      expect(find.text('Sam Rae is unblocked.'), findsOneWidget);
      expect(inSheet(find.text("You haven't blocked anyone.")), findsOneWidget);
      expect(origins(), isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        'control: a refused unblock is still said and recorded once, and '
        'the list is left as it was', (t) async {
      await mount(t);
      await openSheet(t);
      server.failing = isDelete;
      await t.tap(inSheet(find.text('Unblock')));
      await settleReal(t);
      expect(find.textContaining("Couldn't unblock Sam Rae"), findsOneWidget);
      expect(find.text('Sam Rae is unblocked.'), findsNothing);
      expect(origins(), ['community.unblock']);
      expect(inSheet(find.text('Sam Rae')), findsOneWidget);
      await unmountAll(t);
    });

    // M24 · X3 · X1-R4 (REVIEW_I4_X1): the failure is the member's who left,
    // as the success is — recorded, never said on the next account's screen.
    testWidgets(
        'a refused unblock whose answer comes after the account changed: '
        'recorded once, nothing thrown, nothing said to the next account',
        (t) async {
      await mount(t);
      await openSheet(t);
      server.failing = isDelete;
      final hold = server.hold(isDelete);
      await t.tap(inSheet(find.text('Unblock')));
      await settleReal(t);
      expect(server.writes.where(isDelete).map((s) => s.who), [_me],
          reason: 'premise');
      await switchTo(t, memberB);
      expect(find.byType(BlockedMembersSheet), findsNothing,
          reason: "premise: A's tree is gone");

      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "THE defect: the failure was said through A's disposed "
              'messenger');
      expect(origins(), ['community.unblock'],
          reason: 'the failure is still recorded, once');
      expect(find.textContaining("Couldn't unblock"), findsNothing,
          reason: "A's failure is not B's to read");
      expect(find.textContaining('Sam Rae'), findsNothing);
      await unmountAll(t);
    });
  });

  group('block', () {
    testWidgets(
        'the page is left while the block is out; it lands: no false '
        '"Couldn\'t block", nothing recorded, the list refreshed', (t) async {
      await mount(t);
      // The list is read once (empty) and kept: what a stale cache would show.
      await openSheet(t);
      expect(inSheet(find.text("You haven't blocked anyone.")), findsOneWidget);
      await closeSheet(t);

      await t.tap(find.text('go'));
      await settleReal(t);
      await t.tap(find.text('block sam'));
      await settleReal(t);
      expect(find.text('Block Sam Rae?'), findsOneWidget, reason: 'premise');
      final hold = server.hold(isPost);
      await t.tap(find.text('Block'));
      await settleReal(t);
      expect(server.writes.where(isPost).map((s) => s.who), [_me],
          reason: 'premise: the block was sent, as me');
      Navigator.of(t.element(find.text('block sam'))).pop();
      await settleReal(t);
      await t.pump(const Duration(seconds: 1));
      expect(find.text('block sam'), findsNothing, reason: 'premise: left');

      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(find.textContaining("Couldn't block"), findsNothing,
          reason: 'THE defect: a successful block was reported as failed');
      expect(find.text('Sam Rae is blocked.'), findsOneWidget);
      expect(origins(), isEmpty,
          reason: 'THE defect: community.block recorded for a success');

      await t.pump(const Duration(seconds: 5)); // the snack bar goes
      await openSheet(t);
      expect(inSheet(find.text('Sam Rae')), findsOneWidget,
          reason: 'THE defect: the list was not refreshed (served from cache)');
      await unmountAll(t);
    });

    /// The Members page, Block Sam Rae confirmed, the POST held.
    Future<Completer<void>> blockHeld(WidgetTester t) async {
      await t.tap(find.text('go'));
      await settleReal(t);
      await t.tap(find.text('block sam'));
      await settleReal(t);
      expect(find.text('Block Sam Rae?'), findsOneWidget, reason: 'premise');
      final hold = server.hold(isPost);
      await t.tap(find.text('Block'));
      await settleReal(t);
      expect(server.writes.where(isPost).map((s) => s.who), [_me],
          reason: 'premise: the block was sent, as me');
      return hold;
    }

    // M24 · X3 · X1-R3 (REVIEW_I4_X1): the account-change guard on the block
    // path had no test (only unblock's did).
    testWidgets(
        'the account changes (AccountScope disposes the tree) while the '
        'block is out: nothing throws, nothing is recorded, and nothing is '
        'said to the next account', (t) async {
      await mount(t);
      final hold = await blockHeld(t);
      await switchTo(t, memberB);
      expect(find.text('block sam'), findsNothing,
          reason: "premise: A's tree is gone");

      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "the refresh must not reach A's disposed container");
      expect(origins(), isEmpty);
      expect(find.textContaining('Sam Rae'), findsNothing,
          reason: "A's outcome is not B's to read");
      await unmountAll(t);
    });

    // M24 · X3 · X1-R4 (REVIEW_I4_X1).
    testWidgets(
        'a refused block whose answer comes after the account changed: '
        'recorded once, nothing thrown, nothing said to the next account',
        (t) async {
      await mount(t);
      server.failing = isPost;
      final hold = await blockHeld(t);
      await switchTo(t, memberB);
      expect(find.text('block sam'), findsNothing,
          reason: "premise: A's tree is gone");

      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: "THE defect: the failure was said through A's disposed "
              'messenger');
      expect(origins(), ['community.block'],
          reason: 'the failure is still recorded, once');
      expect(find.textContaining("Couldn't block"), findsNothing,
          reason: "A's failure is not B's to read");
      expect(find.textContaining('Sam Rae'), findsNothing);
      await unmountAll(t);
    });

    testWidgets(
        'control: a refused block with the page open is said and '
        'recorded once', (t) async {
      await mount(t);
      server.failing = isPost;
      final hold = await blockHeld(t);
      hold.complete();
      await settleReal(t);
      expect(find.textContaining("Couldn't block Sam Rae"), findsOneWidget);
      expect(find.text('Sam Rae is blocked.'), findsNothing);
      expect(origins(), ['community.block']);
      await unmountAll(t);
    });

    testWidgets('control: a block that lands with the page open is said',
        (t) async {
      await mount(t);
      await t.tap(find.text('go'));
      await settleReal(t);
      await t.tap(find.text('block sam'));
      await settleReal(t);
      await t.tap(find.text('Block'));
      await settleReal(t);
      expect(find.text('Sam Rae is blocked.'), findsOneWidget);
      expect(origins(), isEmpty);
      await unmountAll(t);
    });
  });
}
