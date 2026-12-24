import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/member_switch_server.dart';
import '../support/pump_until.dart';

// Mission 26 · FIXR5, the coaching mode sheet:
//  * R1 (REVIEW_FIXR4): the coaching ended, the sheet was dismissed, then
//    saving the mode failed: nothing was said.
//  * R4: a dismissed sheet still animating out is mounted; an answer arriving
//    then called Navigator.pop, which closed Settings under it.
//
// MOCKED: support/member_switch_server.dart (real auth for A and B; a request
// can be held or failed).
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission26/impl/FIXR5/before/ (logs/FF_all.log).

const _notSaved = 'Could not save coaching mode.';
const _endKey = 'PATCH coach_client_relationships:$memberA';
const _modeKey = 'PATCH user_profiles:$memberA';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    watchAuthChanges();
  });

  void seed({required bool coached}) {
    server.rows.addAll({
      'user_profiles': {
        for (final m in [memberA, memberB])
          m: [
            {
              'id': m,
              'role': 'client',
              'first_name': 'Ana',
              'last_name': 'Lee',
              'coaching_mode': coached ? 'coach_guided' : 'self_guided',
            }
          ],
      },
      if (coached) ...{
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
      },
    });
  }

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Everything waiting goes on, and no time passes: a sheet that is animating
  /// out stays where it is.
  Future<void> drain(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
  }

  Iterable<SeenRequest> modeWrites() => server
      .writes('user_profiles')
      .where((w) => '${w.body}'.contains('coaching_mode'));

  /// Settings, pushed over a home page, as in the app. [scoped]: under the
  /// app's AccountScope; without it the page survives a change of account.
  Future<void> openSettings(WidgetTester t,
      {required bool coached, bool scoped = true}) async {
    seed(coached: coached);
    await t.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router = GoRouter(routes: [
      GoRoute(
          path: '/',
          builder: (context, _) => Scaffold(
                body: TextButton(
                    onPressed: () => context.push('/settings'),
                    child: const Text('open settings')),
              )),
      GoRoute(path: '/settings', builder: (_, __) => const SettingsScreen()),
      GoRoute(
          path: '/coach-marketplace',
          builder: (_, __) => const Scaffold(body: Text('marketplace'))),
    ]);
    addTearDown(router.dispose);
    final overrides = [
      clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
    ];
    final app = MaterialApp.router(
      routerConfig: router,
      builder: (_, child) => Consumer(builder: (_, ref, __) {
        ref.watch(myCoachesProvider);
        return child!;
      }),
    );
    await t.pumpWidget(scoped
        ? AccountScope(overrides: overrides, child: app)
        : ProviderScope(overrides: overrides, child: app));
    await settle(t);
    await t.tap(find.text('open settings'));
    await settle(t);
    expect(find.byType(SettingsScreen), findsOneWidget, reason: 'premise');
  }

  Completer<void> hold(String key) {
    final held = server.holds[key] = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    return held;
  }

  /// Apply in the open sheet; with a coach, "End & switch" too.
  Future<void> apply(WidgetTester t, {required bool coached}) async {
    await t.tap(find.text(coached ? 'Coach Guided' : 'Self Guided'));
    await settle(t);
    await t.tap(find.text(coached ? 'Self Guided' : 'Coach Guided'));
    await settle(t);
    server.seen.clear();
    server.answered.clear();
    reported.clear();
    await t.tap(find.text('Apply'));
    await settle(t);
    if (coached) {
      await t.tap(find.text('End & switch'));
      await settle(t, 4);
    }
  }

  /// Drawn in the sheet whatever it is doing (Apply turns into a spinner).
  final sheet = find.text('You can switch modes at any time.');

  void popSheet(WidgetTester t) => Navigator.of(t.element(sheet)).pop();

  Future<void> dismiss(WidgetTester t) async {
    popSheet(t);
    await settle(t);
    expect(sheet, findsNothing, reason: 'premise');
  }

  /// The save of the mode is out, and it will fail.
  Future<Completer<void>> failingSaveOut(WidgetTester t,
      {required bool coached}) async {
    final held = hold(_modeKey);
    server.fails.add(_modeKey);
    await apply(t, coached: coached);
    expect(modeWrites(), hasLength(1), reason: 'premise: the save is out');
    if (coached) {
      expect(server.answered.map((r) => r.key), contains(_endKey),
          reason: 'premise: the coaching has ended');
    }
    return held;
  }

  Future<void> answer(WidgetTester t, Completer<void> held) async {
    held.complete();
    await settle(t, 14);
  }

  void expectRecorded() => expect(reported.map((f) => f.origin),
      contains('CoachingModeSheet.apply.setMode'));

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  group('R1', () {
    testWidgets(
        'THE defect: the coaching ended, the sheet was swiped away while the '
        'mode was being saved, and the save failed: it is said', (t) async {
      await openSettings(t, coached: true);
      final held = await failingSaveOut(t, coached: true);
      await dismiss(t);
      await answer(t, held);
      expect(find.text(_notSaved), findsOneWidget,
          reason: 'THE defect (R1): coach-guided with no coach, nothing said');
      expectRecorded();
      expect(find.byType(SettingsScreen), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'control (left as it was): no coaching ended, the sheet swiped away, '
        'the save fails: recorded only', (t) async {
      await openSettings(t, coached: false);
      final held = await failingSaveOut(t, coached: false);
      await dismiss(t);
      await answer(t, held);
      expectRecorded();
      expect(find.byType(SnackBar), findsNothing);
      await close(t);
    });

    testWidgets(
        'another account signed in while the dismissed sheet\'s save is out, '
        'on a page that survives it: nothing is said', (t) async {
      await openSettings(t, coached: true, scoped: false);
      final held = await failingSaveOut(t, coached: true);
      await dismiss(t);
      await t.runAsync(() => signInAs(memberB));
      await settle(t);
      await answer(t, held);
      expectRecorded();
      expect(find.text(_notSaved), findsNothing);
      await close(t);
    });

    testWidgets(
        'A -> B -> A while the save is out: the page is gone, and nothing is '
        'said or thrown', (t) async {
      await openSettings(t, coached: true);
      final held = await failingSaveOut(t, coached: true);
      await t.runAsync(() => signInAs(memberB));
      await settle(t);
      await t.runAsync(() => signInAs(memberA));
      await settle(t);
      await answer(t, held);
      expectRecorded();
      expect(find.text(_notSaved), findsNothing);
      await close(t);
    });
  });

  group('R4', () {
    Future<void> answerWhileClosing(
        WidgetTester t, Completer<void> held, String rpc) async {
      popSheet(t);
      await t.pump();
      held.complete();
      await drain(t);
      expect(server.answered.map((r) => r.target), contains(rpc),
          reason: 'premise: the mode was saved');
      expect(sheet, findsOneWidget,
          reason: 'premise: the sheet was still animating out');
      await settle(t);
      expect(sheet, findsNothing);
    }

    testWidgets(
        'THE defect: the save answers while the dismissed sheet animates out: '
        'Settings stays', (t) async {
      await openSettings(t, coached: true);
      final held = hold(_modeKey);
      await apply(t, coached: true);
      await answerWhileClosing(t, held, 'generate_client_plan');
      expect(find.byType(SettingsScreen), findsOneWidget,
          reason: 'THE defect (R4): the page under the sheet was closed');
      await close(t);
    });

    testWidgets(
        'THE defect: the end answers while the dismissed sheet animates out: '
        'the mode is saved and Settings stays', (t) async {
      await openSettings(t, coached: true);
      final held = hold(_endKey);
      await apply(t, coached: true);
      await answerWhileClosing(t, held, 'generate_client_plan');
      expect(modeWrites(), hasLength(1));
      expect(find.byType(SettingsScreen), findsOneWidget,
          reason: 'THE defect (R4): the page under the sheet was closed');
      await close(t);
    });

    testWidgets(
        'THE defect: Coach Guided, the save answers while the dismissed sheet '
        'animates out: Settings stays, no marketplace is opened', (t) async {
      await openSettings(t, coached: false);
      final held = hold(_modeKey);
      await apply(t, coached: false);
      await answerWhileClosing(t, held, 'deactivate_self_generated_plan');
      expect(find.text('marketplace'), findsNothing,
          reason: 'as for a sheet that is already gone');
      expect(find.byType(SettingsScreen), findsOneWidget,
          reason: 'THE defect (R4): the page under the sheet was closed');
      await close(t);
    });

    testWidgets(
        'a page opened over the sheet while the save is out is not the one '
        'closed', (t) async {
      await openSettings(t, coached: true);
      final held = hold(_modeKey);
      await apply(t, coached: true);
      unawaited(Navigator.of(t.element(sheet)).push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('over the sheet')))));
      await settle(t);
      await answer(t, held);
      expect(find.text('over the sheet'), findsOneWidget);
      Navigator.of(t.element(find.text('over the sheet'))).pop();
      await settle(t);
      expect(sheet, findsOneWidget, reason: 'premise');
      expect(find.text('Apply'), findsOneWidget,
          reason: 'FIXR6 (FIN-1): the save is over, so no spinner is left');
      await close(t);
    });

    testWidgets('control: not dismissed, the sheet closes and Settings stays',
        (t) async {
      await openSettings(t, coached: true);
      final held = hold(_modeKey);
      await apply(t, coached: true);
      await answer(t, held);
      await pumpUntil(t, () => sheet.evaluate().isEmpty,
          what: 'the sheet closing', step: const Duration(milliseconds: 100));
      expect(find.byType(SettingsScreen), findsOneWidget);
      await close(t);
    });

    testWidgets('control: Coach Guided, not dismissed, opens the marketplace',
        (t) async {
      await openSettings(t, coached: false);
      final held = hold(_modeKey);
      await apply(t, coached: false);
      await answer(t, held);
      expect(find.text('marketplace'), findsOneWidget);
      expect(sheet, findsNothing);
      await close(t);
    });
  });
}
