import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';
import '../support/pump_until.dart';

// Mission 27 · B7 · D-18 (M26-TIA-4). m26_fixr4_coaching_mode_dismissed_test
// .dart:161-168, "control: swiped away and the end fails: no mode is saved",
// asserts only that no mode was written after a fixed settle. It also passes
// when the failed end never reaches the app (nothing then writes a mode
// either): it has no positive completion signal.
//
// The same control here first waits for the app to have HANDLED the failed
// end: its failure recorded by the sheet (`CoachingModeSheet.apply.cancelCoach`)
// and the coach reads made again after it was answered (the sheet's
// "one of several may have ended: re-read" in the failure branch). Only then
// is "no mode is saved" asserted. Expected values are the M26 control's.
// The M26 file is not changed.
//
// MOCKED: support/member_switch_server.dart (real auth for A and B; the end
// is held), as the M26 file.
// HOW TO SEE IT FAIL: the mutant `c_end_failure_never_answers` (B7
// logs/mut_c_end_failure_never_answers.log): the failed end never returns to
// the app. The M26 control passes it; this one fails (no signal).

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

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
    server.rows.addAll({
      'user_profiles': {
        for (final m in [memberA, memberB])
          m: [
            {
              'id': m,
              'role': 'client',
              'first_name': 'Ana',
              'last_name': 'Lee',
              'coaching_mode': 'coach_guided',
            }
          ],
      },
      'coach_client_relationships': {
        for (final m in [memberA, memberB])
          m: [
            {'id': 'rel', 'coach_id': 'coach-a', 'status': 'active'}
          ],
      },
      'public_profiles': {
        for (final m in [memberA, memberB])
          m: [
            {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'}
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

  Iterable<SeenRequest> modeWrites() => server
      .writes('user_profiles')
      .where((w) => '${w.body}'.contains('coaching_mode'));

  const key = 'PATCH coach_client_relationships:$memberA';

  testWidgets(
      'control: swiped away and the end fails: once the app has handled the '
      'failure (recorded, the coach reads made again), no mode is saved',
      (t) async {
    await t.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(AccountScope(
      overrides: [
        clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
      ],
      child: MaterialApp(
        home: const SettingsScreen(),
        builder: (_, child) => Consumer(builder: (_, ref, __) {
          ref.watch(myCoachesProvider);
          return child!;
        }),
      ),
    ));
    await settle(t);
    await t.tap(find.text('Coach Guided'));
    await settle(t);
    await t.tap(find.text('Self Guided'));
    await settle(t);
    final held = server.holds[key] = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    server.fails.add(key);
    server.seen.clear();
    reported.clear();
    await t.tap(find.text('Apply'));
    await settle(t);
    await t.tap(find.text('End & switch'));
    await settle(t, 4);
    expect(server.writes('coach_client_relationships'), hasLength(1),
        reason: 'premise: the end is out');
    t.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(t);
    expect(find.text('Apply'), findsNothing, reason: 'premise: swiped away');

    // Everything seen from here on comes after the end is answered.
    final releasedAt = server.seen.length;
    held.complete();
    await pumpUntil(t, () => server.answered.any((r) => r.key == key),
        what: 'the failed end answered',
        step: const Duration(milliseconds: 50));
    bool readAgain() => server.seen
        .skip(releasedAt)
        .any((r) => r.isRead && r.target == 'coach_client_relationships');
    await pumpUntil(
        t,
        () =>
            reported.any(
                (f) => f.origin == 'CoachingModeSheet.apply.cancelCoach') &&
            readAgain(),
        what: 'the app handled the failed end (recorded, coach reads again)',
        step: const Duration(milliseconds: 50));
    await settle(t, 14);
    expect(modeWrites(), isEmpty, reason: "the M26 control's assertion");
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  });
}
