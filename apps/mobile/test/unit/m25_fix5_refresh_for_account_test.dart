import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · FIX5 · `refreshForAccount` (account_scope.dart), the one
// helper every "captured container, then refresh after the wait" site now
// goes through (M25-SEC-04, M25-DI-06, REVIEW_W7 N8).
//
// What it must do, under the REAL AccountScope and the real auth client:
//  * the same generation: [act] runs on the captured container;
//  * A -> B -> A: [act] runs on A's NEW container, never the captured one
//    (AccountScope disposed it);
//  * A -> B: [act] does not run at all;
//  * a disposed container is never touched, nor a scope that is gone;
//  * signed in again as A before AccountScope has heard of it: the current
//    generation is still B's, and [act] does not run on it;
//  * a container no AccountScope made: [act] runs on it only while the owner
//    is signed in and it is not disposed.
//
// MOCKED: support/two_member_postgrest.dart (the real gotrue client, A and B
// on one device). Nothing here sends a request.
// FAIL-FIRST: the helper is new; against account_scope.dart from
// cplus-run/mission25/impl/FIX5/before/ this file does not compile. The
// behaviour is pinned by the mutants (logs/mut_HELPER_*.log).

void main() {
  final server = TwoMemberPostgrest();
  final left = <String>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    left.clear();
  });

  /// The container the page under AccountScope is built in now.
  ProviderContainer current(WidgetTester t) =>
      ProviderScope.containerOf(t.element(find.text('page')), listen: false);

  Future<ProviderContainer> mount(WidgetTester t) async {
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(
        onOwnerLeft: left.add,
        child: const MaterialApp(home: Scaffold(body: Text('page')))));
    await settleReal(t);
    return current(t);
  }

  bool disposed(ProviderContainer c) {
    try {
      c.read(accountGenerationProvider);
      return false;
    } on StateError {
      return true;
    }
  }

  testWidgets('the same generation: act runs once, on the captured container',
      (t) async {
    final captured = await mount(t);
    final ran = <ProviderContainer>[];
    refreshForAccount(captured, memberA, ran.add);
    expect(ran, hasLength(1));
    expect(identical(ran.single, captured), isTrue);
    await unmountAll(t);
  });

  testWidgets(
      "A -> B -> A: act runs on A's NEW container, never on the captured "
      '(disposed) one', (t) async {
    final captured = await mount(t);
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    final now = current(t);
    expect(identical(now, captured), isFalse,
        reason: 'premise: a new generation for A');
    expect(disposed(captured), isTrue,
        reason: "premise: AccountScope disposed A's first container");
    expect(now.read(accountGenerationProvider).number, 2,
        reason: 'premise: the third generation');
    final ran = <ProviderContainer>[];
    refreshForAccount(captured, memberA, ran.add);
    expect(ran, hasLength(1),
        reason: 'FIX5: the refresh went to the disposed container and did '
            'nothing');
    expect(identical(ran.single, now), isTrue);
    await unmountAll(t);
  });

  testWidgets("A -> B: act does not run (B's generation is not A's)",
      (t) async {
    final captured = await mount(t);
    await switchTo(t, memberB);
    final ran = <ProviderContainer>[];
    refreshForAccount(captured, memberA, ran.add);
    expect(ran, isEmpty);
    await unmountAll(t);
  });

  testWidgets('A -> B -> signed out: act does not run', (t) async {
    final captured = await mount(t);
    await switchTo(t, memberB);
    await signOutNow(t);
    final ran = <ProviderContainer>[];
    refreshForAccount(captured, memberA, ran.add);
    expect(ran, isEmpty);
    await unmountAll(t);
  });

  testWidgets(
      'a disposed captured container is never touched, and nothing runs once '
      'the scope itself is gone', (t) async {
    final captured = await mount(t);
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    expect(disposed(captured), isTrue, reason: 'premise');
    final ran = <ProviderContainer>[];
    refreshForAccount(captured, memberA, ran.add);
    // M25 · FIX6 · TIA-09: act ran, once, so the two checks below are not
    // vacuously true of an empty list.
    expect(ran, hasLength(1), reason: "premise: act ran in A's generation");
    expect(ran.where((c) => identical(c, captured)), isEmpty);
    expect(ran.every((c) => !disposed(c)), isTrue);
    final last = current(t);
    await t.pumpWidget(const SizedBox());
    expect(disposed(last), isTrue, reason: 'premise: the scope disposed it');
    ran.clear();
    refreshForAccount(captured, memberA, ran.add);
    refreshForAccount(last, memberA, ran.add);
    expect(ran, isEmpty);
    await unmountAll(t);
  });

  testWidgets(
      'A is signed in again but AccountScope has not heard of it yet: the '
      "current generation is still B's, and act does not run on it", (t) async {
    // Heard BEFORE AccountScope hears it: subscribed before the scope is.
    final ran = <ProviderContainer>[];
    ProviderContainer? captured;
    var armed = false;
    var scopeHadHeard = true;
    final sub = Supabase.instance.client.auth.onAuthStateChange.listen((s) {
      if (!armed || s.session?.user.id != memberA) return;
      armed = false;
      scopeHadHeard = left.contains(memberB);
      refreshForAccount(captured!, memberA, ran.add);
    });
    addTearDown(sub.cancel);
    captured = await mount(t);
    await switchTo(t, memberB);
    expect(left, [memberA], reason: 'premise: the scope followed A -> B');
    armed = true;
    await switchTo(t, memberA);
    expect(armed, isFalse, reason: "premise: A's arrival was heard");
    expect(scopeHadHeard, isFalse,
        reason: 'premise: heard before AccountScope (B had not left yet)');
    expect(ran, isEmpty,
        reason: "the current generation was B's: refreshing it would read "
            "A's data into B's tree");
    // Not vacuous: once AccountScope has followed, A's generation is.
    refreshForAccount(captured, memberA, ran.add);
    expect(ran, hasLength(1));
    expect(identical(ran.single, current(t)), isTrue);
    await unmountAll(t);
  });

  group('a container no AccountScope made (as before FIX5)', () {
    testWidgets(
        'act runs on it while the owner is signed in, not for anyone else, '
        'and never once it is disposed', (t) async {
      await t.runAsync(() => signInAs(memberA));
      final c = ProviderContainer();
      final ran = <ProviderContainer>[];
      refreshForAccount(c, memberA, ran.add);
      expect(ran, hasLength(1));
      expect(identical(ran.single, c), isTrue);
      ran.clear();
      refreshForAccount(c, memberB, ran.add);
      expect(ran, isEmpty, reason: 'B is not signed in');
      c.dispose();
      refreshForAccount(c, memberA, ran.add);
      expect(ran, isEmpty, reason: 'disposed');
    });
  });
}
