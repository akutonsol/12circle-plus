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

// Mission 26 · FIXR4 · R4A-3: the member confirmed "End & switch" and swiped
// the sheet away while the coaching was being ended. The coaching ended, the
// mode chosen with it was never sent: coach-guided with no coach, and nothing
// said.
//
// The switch is now finished for the same signed-in member, in the same
// account generation, unless a later Apply was tapped. A -> B -> A is left as
// it was (the sheet closed with its session): pinned here.
//
// MOCKED: support/member_switch_server.dart (real auth for A and B; the end is
// held).
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission26/impl/FIXR4/before/ (logs/FF_all.log).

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

  Future<void> openSheet(WidgetTester t, String row, String choose) async {
    await t.tap(find.text(row));
    await settle(t);
    await t.tap(find.text(choose));
    await settle(t);
  }

  /// A confirmed "End & switch" to Self Guided; the end is held.
  Future<Completer<void>> endOut(WidgetTester t, {bool fails = false}) async {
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
    await openSheet(t, 'Coach Guided', 'Self Guided');
    final held = server.holds[key] = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    if (fails) server.fails.add(key);
    server.seen.clear();
    reported.clear();
    await t.tap(find.text('Apply'));
    await settle(t);
    await t.tap(find.text('End & switch'));
    await settle(t, 4);
    expect(server.writes('coach_client_relationships'), hasLength(1),
        reason: 'premise: the end is out');
    return held;
  }

  Future<void> dismiss(WidgetTester t) async {
    t.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(t);
    expect(find.text('Apply'), findsNothing, reason: 'premise');
  }

  Future<void> answer(WidgetTester t, Completer<void> held) async {
    held.complete();
    await settle(t, 14);
  }

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets(
      'THE defect: the sheet swiped away while the coaching is ended: the '
      'chosen mode is still saved, for that member', (t) async {
    final held = await endOut(t);
    await dismiss(t);
    await answer(t, held);
    expect(modeWrites(), hasLength(1),
        reason: 'THE defect (R4A-3): ended, and left coach-guided');
    final sent = modeWrites().single;
    expect((sent.who, sent.query['id'], sent.row['coaching_mode']),
        (memberA, 'eq.$memberA', 'self_guided'));
    expect(server.writes('generate_client_plan').single.who, memberA);
    expect(find.byType(SnackBar), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('control: swiped away and the end fails: no mode is saved',
      (t) async {
    final held = await endOut(t, fails: true);
    await dismiss(t);
    await answer(t, held);
    expect(modeWrites(), isEmpty);
    await close(t);
  });

  testWidgets(
      'swiped away, the coaching ends and the mode save fails: recorded and '
      'said', (t) async {
    final held = await endOut(t);
    await dismiss(t);
    server.fails.add('PATCH user_profiles:$memberA');
    await answer(t, held);
    expect(modeWrites(), hasLength(1),
        reason: 'THE defect (R4A-3): the save was never tried');
    expect(reported.map((f) => f.origin),
        contains('CoachingModeSheet.apply.setMode'));
    // M26 · FIXR5 · R1.
    expect(find.text('Could not save coaching mode.'), findsOneWidget);
    await close(t);
  });

  testWidgets(
      'a later Apply wins: reopened and "Keep my coach" chosen, the dismissed '
      'sheet saves nothing', (t) async {
    final held = await endOut(t);
    await dismiss(t);
    await openSheet(t, 'Coach Guided', 'Self Guided');
    await t.tap(find.text('Apply'));
    await settle(t);
    await t.tap(find.text('Keep my coach'));
    await settle(t);
    await dismiss(t);
    await answer(t, held);
    expect(modeWrites(), isEmpty,
        reason: 'the newer choice was to keep the coach');
    await close(t);
  });

  for (final dismissedFirst in [true, false]) {
    testWidgets(
        'A -> B -> A while the coaching is ended'
        '${dismissedFirst ? ', the sheet swiped away first' : ''}: no mode is '
        'sent, nothing recorded as a failed save', (t) async {
      final held = await endOut(t);
      if (dismissedFirst) await dismiss(t);
      await t.runAsync(() => signInAs(memberB));
      await settle(t);
      await t.runAsync(() => signInAs(memberA));
      await settle(t);
      await answer(t, held);
      expect(modeWrites(), isEmpty);
      expect(reported.map((f) => f.origin),
          isNot(contains('CoachingModeSheet.apply.setMode')));
      expect(find.byType(SnackBar), findsNothing);
      await close(t);
    });
  }
}
