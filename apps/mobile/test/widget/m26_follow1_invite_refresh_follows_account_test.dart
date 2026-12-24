import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/router/app_router.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/pending_invite.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FOLLOW1 · REVIEW_W2 F2 / W5 notes (app_router.dart
// `_redeemInvite`): the re-reads after a coach invite is redeemed follow the
// ACCOUNT.
//
// `PendingInvite.redeem` binds the attempt to the account signed in when it is
// called. The redemption was slow and A signed out and back in (A -> B -> A):
// A's first router is disposed, so `live()` was false and nothing was re-read,
// while A's new generation had read its coach and plan before the link landed
// (it does not redeem again: it began signed in). The re-reads now go through
// `refreshForAccount` for the account the invite was redeemed for. Who redeems,
// and when, is unchanged: each test sees exactly one redemption, A's.
//
// Both ways in: the sign-in the router hears of, and the /signup?invite= link
// opened while signed in.
//
// MOCKED: support/coach_tools_server.dart holds the RPC; the three reads are
// counting overrides on every generation's container.
// HOW TO SEE IT FAIL: app_router.dart from
// cplus-run/mission26/impl/FOLLOW1/before/ (logs/INVITE_before.log).

const _names = ['coach', 'coaches', 'plan'];

/// Reads per name, per member.
final _reads = <String, Map<String, int>>{};

int _readsOf(String name, String who) => _reads[name]?[who] ?? 0;

void _count(Ref ref, String name) {
  final who = ref.watch(currentUserProvider)?.id ?? 'nobody';
  final of = _reads.putIfAbsent(name, () => {});
  of[who] = (of[who] ?? 0) + 1;
}

bool _redeem(Sent s) => s.table == 'accept_coach_invite';

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];
  Completer<void>? held;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    _reads.clear();
    held = null;
    setFailureSink(reported.add);
  });
  tearDown(() {
    final h = held;
    if (h != null && !h.isCompleted) h.complete();
    resetFailureSink();
  });

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    assignedCoachProvider.overrideWith((ref) async {
      _count(ref, 'coach');
      return null;
    }),
    myCoachesProvider.overrideWith((ref) async {
      _count(ref, 'coaches');
      return const [];
    }),
    clientPlanProvider.overrideWith((ref) async {
      _count(ref, 'plan');
      return ClientPlan.values.first;
    }),
  ];

  Widget watching(Widget child) => Consumer(builder: (context, ref, _) {
        ref.watch(assignedCoachProvider);
        ref.watch(myCoachesProvider);
        ref.watch(clientPlanProvider);
        return child;
      });

  Map<String, int> snapshot(String who) =>
      {for (final n in _names) n: _readsOf(n, who)};

  /// Releases the held redemption, then waits until it HAS gone on and the
  /// counted reads and the server's log are still.
  Future<void> release(WidgetTester t) async {
    var resumed = false;
    unawaited(held!.future.then((_) => resumed = true));
    held!.complete();
    int counts() =>
        _reads.values.fold(0, (n, of) => of.values.fold(n, (m, v) => m + v));
    final clock = Stopwatch()..start();
    var still = 0;
    var seen = '';
    while (still < 8) {
      if (clock.elapsed > const Duration(seconds: 30)) {
        fail('Not settled after 30 s: the redemption went on: $resumed.');
      }
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 80));
      final now = '${counts()}/${server.log.length}';
      still = resumed && now == seen ? still + 1 : 0;
      seen = now;
    }
  }

  void view(WidgetTester t) {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
  }

  /// A signs in on a signed-out app that holds an invite: the router redeems.
  Future<void> signInHeld(WidgetTester t) async {
    view(t);
    SharedPreferences.setMockInitialValues({PendingInvite.storageKey: 'tok-1'});
    await t.runAsync(signOut);
    await t.pumpWidget(AccountScope(
        overrides: overrides,
        child: Consumer(builder: (context, ref, _) {
          ref.watch(routerProvider);
          return MaterialApp(home: watching(const SizedBox.shrink()));
        })));
    await settleReal(t);
    expect(server.log.where(_redeem), isEmpty, reason: 'premise: signed out');
    held = server.hold(_redeem);
    await switchTo(t, memberA);
    await pumpUntil(t, () => server.log.any(_redeem),
        what: 'the redemption is out');
  }

  /// A, signed in, opens the invite link: the redirect redeems.
  Future<void> linkHeld(WidgetTester t) async {
    view(t);
    SharedPreferences.setMockInitialValues({});
    server.tables['user_profiles'] = [
      for (final id in [memberA, memberB])
        {'id': id, 'role': 'client', 'onboarding_complete': false}
    ];
    t.binding.platformDispatcher.defaultRouteNameTestValue = '/forgot-password';
    addTearDown(t.binding.platformDispatcher.clearDefaultRouteNameTestValue);
    await t.runAsync(() => signInAs(memberA));
    late GoRouterHolder holder;
    await t.pumpWidget(AccountScope(
        overrides: overrides,
        child: Consumer(builder: (context, ref, _) {
          final router = ref.watch(routerProvider);
          holder = GoRouterHolder(() => router.go('/signup?invite=tok-2'));
          return MaterialApp.router(
              routerConfig: router,
              builder: (context, child) => watching(child!));
        })));
    await settleReal(t, rounds: 10);
    expect(server.log.where(_redeem), isEmpty,
        reason: 'premise: no invite yet');
    held = server.hold(_redeem);
    holder.openLink();
    await settleReal(t, rounds: 10);
    await pumpUntil(t, () => server.log.any(_redeem),
        what: 'the redemption is out');
  }

  for (final (what, start) in [
    ('the sign-in the router hears of', signInHeld),
    ('the invite link opened signed in', linkHeld),
  ]) {
    group('redeemed by $what', () {
      testWidgets(
          'THE defect: A -> B -> A while the redemption is out, then it '
          "lands: A's NEW generation reads its coach and plan again",
          (t) async {
        await start(t);
        await switchTo(t, memberB);
        await switchTo(t, memberA);
        final before = snapshot(memberA);
        final ofB = snapshot(memberB);
        expect(before.values, everyElement(greaterThan(0)),
            reason: "premise: A's new generation had read them");
        await release(t);
        expect(snapshot(memberA),
            {for (final e in before.entries) e.key: e.value + 1},
            reason: "the re-reads ran on A's first router, disposed");
        expect(snapshot(memberB), ofB, reason: 'nothing for B');
        expect(server.log.where(_redeem).map((s) => s.who), [memberA],
            reason: 'one redemption, A\'s');
        expect(t.takeException(), isNull);
        await unmountAll(t);
      });

      testWidgets(
          'control: A -> B while it is out, then it lands: nothing is read '
          'again, for B or as A', (t) async {
        await start(t);
        await switchTo(t, memberB);
        final ofA = snapshot(memberA);
        final ofB = snapshot(memberB);
        await release(t);
        expect(snapshot(memberA), ofA);
        expect(snapshot(memberB), ofB);
        expect(server.log.where(_redeem).map((s) => s.who), [memberA]);
        expect(t.takeException(), isNull);
        await unmountAll(t);
      });

      testWidgets('control: no switch: read again once, as before', (t) async {
        await start(t);
        final before = snapshot(memberA);
        await release(t);
        expect(snapshot(memberA),
            {for (final e in before.entries) e.key: e.value + 1});
        expect(server.log.where(_redeem).map((s) => s.who), [memberA]);
        expect(t.takeException(), isNull);
        await unmountAll(t);
      });
    });
  }
}

/// Opens the invite link on the router the app has now.
class GoRouterHolder {
  const GoRouterHolder(this.openLink);
  final void Function() openLink;
}
