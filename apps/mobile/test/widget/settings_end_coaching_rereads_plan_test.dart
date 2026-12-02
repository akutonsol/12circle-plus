// DD-F2 (deep-dive 2026-12-02) · Settings' "End & switch" that ends coaching but
// then fails to save the new mode left clientPlanProvider cached at
// coach_guided, so PaywallGate kept Messages, Bookings and Action Items unlocked
// after coaching had ended (the #162 defect, fixed on the Profile path only).
// The plan must be re-read whenever coaching ended, whatever happens next.
//
// Harness copied from settings_end_coaching_keeps_its_member_test.dart:
// P0-FL-62b · Settings' switch to Self-Guided ends a PAID coach for the member
// whose sheet it is, at every step (cancelCoach is given that member), and a
// stop for a changed account is said to nobody and recorded once.
//
// The real SettingsScreen, row, sheet and CoachRelationshipService; real auth
// transitions; no AccountScope; the screen stays mounted across the switch.
// A and B each pay coach Avery (one active coaching subscription each).
//
// Round 2 (QA's matrix gaps): B signs in over A's open "End coaching" dialog;
// A's "End & switch" lands the instant B is signed in, before any frame or
// screen listener; POSITIVE CONTROLS through a token refresh during the
// cancellation and after A signs out and back in.
import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Midday UTC: the same calendar day wherever the test runs (it is shown local).
const _endsAt = '2027-03-03T12:00:00Z';
const _endsSaid = 'Your coaching continues until Mar 3, the end of the period '
    'you have paid for, then ends. Your coach has been notified.';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  late ProviderContainer container;
  var planReads = 0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    watchAuthChanges();
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    Map<String, Object?> me(String id, String name) => {
          'id': id, 'role': 'client', 'first_name': name, 'last_name': 'Lee',
          'coaching_mode': 'coach_guided',
        };
    server.rows.addAll({
      'user_profiles': {
        memberA: [me(memberA, 'Ana')],
        memberB: [me(memberB, 'Ben')],
      },
      'coach_client_relationships': {
        for (final m in [memberA, memberB])
          m: [{'id': 'rel-$m', 'coach_id': 'coach-a', 'status': 'active'}],
      },
      'public_profiles': {
        for (final m in [memberA, memberB])
          m: [{'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'}],
      },
      'subscriptions': {
        for (final m in [memberA, memberB])
          m: [{'id': 'sub-$m', 'current_period_end': _endsAt}],
      },
    });
    server.functions['cancel-subscription'] = {'ok': true, 'endsAt': _endsAt};
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t,
      {Future<void> Function(WidgetTester)? first}) async {
    await t.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    planReads = 0;
    container = ProviderContainer(overrides: [
      clientPlanProvider.overrideWith((ref) async {
        planReads++;
        return ClientPlan.coachGuided;
      }),
    ]);
    addTearDown(container.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: SettingsScreen()),
    ));
    await settle(t);
    if (first != null) await first(t);
    expect(find.text('Coach Guided'), findsOneWidget, reason: 'premise');
    // Ask to switch to Self-Guided, up to "End & switch".
    await t.tap(find.text('Coach Guided'));
    await settle(t);
    await t.tap(find.text('Self Guided'));
    await settle(t);
    await t.tap(find.text('Apply'));
    await settle(t);
    expect(find.text('End & switch'), findsOneWidget, reason: 'premise');
    server.seen.clear();
    reported.clear();
  }

  Future<void> close(WidgetTester t) async {
    for (final h in server.holds.values) {
      if (!h.isCompleted) h.complete();
    }
    await settle(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  Iterable<AppFailure> accountChanges() => reported
      .where((f) => '${f.error}'.contains('the signed-in account changed'));

  Iterable<SeenRequest> invokes() => server.writes('cancel-subscription');

  void nothingSaidToB() {
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('continues until'), findsNothing);
    expect(find.textContaining('Could not save'), findsNothing);
    expect(find.textContaining('account changed'), findsNothing);
  }

  testWidgets('coaching ended, then saving the mode FAILS: the plan is re-read '
      '(it no longer unlocks coaching features from the cache)', (t) async {
    await open(t);
    final before = planReads;
    server.fails.add('PATCH user_profiles:$memberA');
    await t.tap(find.text('End & switch'));
    await settle(t, 12);
    expect(invokes().map((r) => r.who), [memberA], reason: 'premise: coaching ended');
    expect(reported.map((f) => f.origin), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the mode save failed (its snackbar queues behind the '
            'end-of-coaching one)');
    expect(planReads, greaterThan(before),
        reason: 'THE defect: only the coach lists were re-read, so the cached '
            'coach_guided plan kept the coaching features unlocked');
    await close(t);
  });

  testWidgets('control: coaching ended and the mode saved: the plan is re-read',
      (t) async {
    await open(t);
    final before = planReads;
    await t.tap(find.text('End & switch'));
    await settle(t, 12);
    expect(find.text(_endsSaid), findsOneWidget);
    expect(planReads, greaterThan(before));
    await close(t);
  });
}
