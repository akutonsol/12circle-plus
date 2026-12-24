import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2 · I4A-11 — the chain and the member (companion to
// m25_w2_i4a11_intake_progress_saves_in_order_test.dart).
//
// Intake progress saves now run one after another (I4A-11). A chain must
// not carry a save across members:
//  1. a save that member A asked for, still waiting in A's chain when B
//     signs in, is not sent once B's answers are on screen — it would store
//     B's step and mark B's onboarding incomplete although B did nothing
//     (B arrived by a switch: they are saved only once they answer or move
//     on);
//  2. B's own saves do not wait behind A's save that is still in flight.
//
// These are guards of the fix's own design, not of the defect: before it
// there was no chain (each save was sent at once, as its member), so both
// pass on the old file too. They are what the chain's account handling is
// mutated against.
//
// MOCKED: MemberSwitchServer (real auth client, two members); A's
// user_profiles PATCHes are held (`holds`) to keep A's save in flight.

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {
            'id': memberA,
            'onboarding_step': 0,
            'first_name': 'Ana',
            'last_name': 'Lee'
          }
        ],
        memberB: [
          {
            'id': memberB,
            'onboarding_step': 0,
            'first_name': 'Bo',
            'last_name': 'Ng'
          }
        ],
      },
    });
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(430, 1200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(find.text('Get Started'), findsWidgets, reason: 'premise: step 0');
  }

  /// One `_saveProgress`, as the app losing focus fires it.
  Future<void> background(WidgetTester t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await settle(t, 3);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    Supabase.instance.client.auth.stopAutoRefresh();
    await settle(t, 3);
  }

  /// Step saves (PATCHes of user_profiles carrying `onboarding_step`) by
  /// [who].
  List<Object?> stepSaves(String who) => [
        for (final r in server.seen)
          if (r.method == 'PATCH' &&
              r.target == 'user_profiles' &&
              r.who == who &&
              r.body is Map &&
              (r.body as Map).containsKey('onboarding_step'))
            (r.body as Map)['onboarding_step'],
      ];

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets(
      'a save A asked for, still queued when B signs in, is not sent as B',
      (t) async {
    await open(t);
    final hold =
        server.holds['PATCH user_profiles:$memberA'] = Completer<void>();
    await background(t); // A's step-0 save: in flight
    await t.tap(find.text('Get Started').first); // A's step-1 save
    await settle(t, 3);

    await t.runAsync(() => signInAs(memberB));
    await settle(t);
    expect(find.text('Get Started'), findsWidgets,
        reason: 'premise: B\'s own step 0 is on screen');

    hold.complete();
    await settle(t);
    await settle(t);
    expect(stepSaves(memberB), isEmpty,
        reason: 'B has not answered or moved on: nothing of A\'s queue may '
            'store a step for B');
    await close(t);
    await t.runAsync(() => signInAs(memberA));
  });

  testWidgets(
      'B\'s own save is sent at once, not behind A\'s save still in flight',
      (t) async {
    await open(t);
    final hold =
        server.holds['PATCH user_profiles:$memberA'] = Completer<void>();
    await background(t); // A's step-0 save: in flight, and stays so

    await t.runAsync(() => signInAs(memberB));
    await settle(t);
    expect(find.text('Get Started'), findsWidgets,
        reason: 'premise: B\'s own step 0 is on screen');
    await t.tap(find.text('Get Started').first);
    await settle(t);
    expect(stepSaves(memberB), contains(1),
        reason: 'B moved on: B\'s step is stored while A\'s save is still '
            'held');

    hold.complete();
    await settle(t);
    await close(t);
    await t.runAsync(() => signInAs(memberA));
  });
}
