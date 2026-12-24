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

// Mission 27 · B5, the coaching mode sheet (M26 ledger §3):
//  * D-08: the sheet swiped away while the coaching is being ended, and the
//    end fails: nothing was said (with the sheet open it is). The existing
//    sentence is now said on Settings while it is still there, as FIXR5 R1
//    does for a failed save. With Settings left too nothing is said, as
//    coaching_mode_row_keeps_its_owner_test.dart (older than M27) pins.
//  * D-10: a later Apply did not silence an older dismissed sheet's sentence:
//    "Could not save coaching mode." after the newer choice was saved. The
//    newest Apply now decides (as FIXR4 R4A-3 does for the save itself).
//  * D-11: a sheet still animating out, when the coaches read answered,
//    opened the "End coaching with ...?" dialog. Only a sheet that is still
//    open asks now (a page opened over it is left as it was).
// No new wording.
//
// MOCKED: support/member_switch_server.dart (real auth for A and B; a request
// can be held or failed).
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission27/implementations/B5_coaching_sheet_misc/before/
// (logs/FF_coaching_before.log).

const _notSaved = 'Could not save coaching mode.';
const _endKey = 'PATCH coach_client_relationships:$memberA';
const _modeKey = 'PATCH user_profiles:$memberA';
const _coachesKey = 'GET coach_client_relationships:$memberA';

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
      {bool coached = true, bool scoped = true}) async {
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

  /// Drawn in the sheet whatever it is doing (Apply turns into a spinner).
  final sheet = find.text('You can switch modes at any time.');
  final endDialog = find.textContaining('End coaching with');

  /// Opens the sheet from the row (labelled [row]) and picks [choose].
  Future<void> openSheet(WidgetTester t, String row, String choose) async {
    await t.tap(find.text(row));
    await settle(t);
    expect(sheet, findsOneWidget, reason: 'premise: the sheet is open');
    await t.tap(find.text(choose).last);
    await settle(t);
  }

  Future<void> tapApply(WidgetTester t) async {
    server.seen.clear();
    server.answered.clear();
    reported.clear();
    await t.tap(find.text('Apply'));
    await settle(t);
  }

  /// "End & switch" to Self Guided, confirmed; the end is held.
  Future<Completer<void>> endOut(WidgetTester t, {bool fails = false}) async {
    await openSheet(t, 'Coach Guided', 'Self Guided');
    final held = hold(_endKey);
    if (fails) server.fails.add(_endKey);
    await tapApply(t);
    await t.tap(find.text('End & switch'));
    await settle(t, 4);
    expect(server.writes('coach_client_relationships'), hasLength(1),
        reason: 'premise: the end is out');
    return held;
  }

  void popSheet(WidgetTester t) => Navigator.of(t.element(sheet)).pop();

  Future<void> dismiss(WidgetTester t) async {
    popSheet(t);
    await settle(t);
    expect(sheet, findsNothing, reason: 'premise');
  }

  Future<void> answer(WidgetTester t, Completer<void> held) async {
    held.complete();
    await settle(t, 14);
  }

  List<String> origins() => [for (final f in reported) f.origin];

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  group('D-08: the end fails after the sheet was swiped away', () {
    testWidgets(
        'THE defect: the sheet swiped away while the coaching is ended, and '
        'the end fails: it is said, once, and nothing else is sent', (t) async {
      await openSettings(t);
      final held = await endOut(t, fails: true);
      await dismiss(t);
      await answer(t, held);
      expect(find.text(_notSaved), findsOneWidget,
          reason: 'THE defect (D-08): the end failed, nothing was said');
      expect(origins(), contains('CoachingModeSheet.apply.cancelCoach'));
      expect(modeWrites(), isEmpty, reason: 'the coaching did not end');
      expect(find.byType(SettingsScreen), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'control (as before): the sheet open, the end fails: the sheet says '
        'it, once, and stays', (t) async {
      await openSettings(t);
      final held = await endOut(t, fails: true);
      await answer(t, held);
      expect(find.text(_notSaved), findsOneWidget);
      expect(sheet, findsOneWidget);
      expect(find.text('Apply'), findsOneWidget);
      expect(modeWrites(), isEmpty);
      await close(t);
    });

    testWidgets(
        'control (pinned before M27): the sheet and Settings both left while '
        'the coaching is ended, and it fails: nothing is said', (t) async {
      await openSettings(t);
      final held = await endOut(t, fails: true);
      await dismiss(t);
      Navigator.of(t.element(find.byType(SettingsScreen))).pop();
      await settle(t);
      expect(find.byType(SettingsScreen), findsNothing, reason: 'premise');
      expect(find.text('open settings'), findsOneWidget,
          reason: 'premise: the page before, a Scaffold');
      await answer(t, held);
      expect(origins(), contains('CoachingModeSheet.apply.cancelCoach'),
          reason: 'premise: the end failed');
      expect(find.text(_notSaved), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(modeWrites(), isEmpty);
      await close(t);
    });

    testWidgets(
        'another account signed in while the dismissed sheet\'s end is out, '
        'on a page that survives it, then it fails: nothing is said',
        (t) async {
      await openSettings(t, scoped: false);
      final held = await endOut(t, fails: true);
      await dismiss(t);
      await t.runAsync(() => signInAs(memberB));
      await settle(t);
      await answer(t, held);
      expect(find.text(_notSaved), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(modeWrites(), isEmpty);
      await close(t);
    });

    testWidgets(
        'A -> B -> A while the dismissed sheet\'s end is out, then it fails: '
        'the page is gone, and nothing is said or thrown', (t) async {
      await openSettings(t);
      final held = await endOut(t, fails: true);
      await dismiss(t);
      await t.runAsync(() => signInAs(memberB));
      await settle(t);
      await t.runAsync(() => signInAs(memberA));
      await settle(t);
      await answer(t, held);
      expect(find.text(_notSaved), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(modeWrites(), isEmpty);
      await close(t);
    });

    testWidgets(
        'a later Apply wins: reopened and "Keep my coach" chosen, then the '
        'dismissed sheet\'s end fails: that is not said', (t) async {
      await openSettings(t);
      final held = await endOut(t, fails: true);
      await dismiss(t);
      await openSheet(t, 'Coach Guided', 'Self Guided');
      await tapApply(t);
      await t.tap(find.text('Keep my coach'));
      await settle(t);
      await dismiss(t);
      await answer(t, held);
      expect(origins(), contains('CoachingModeSheet.apply.cancelCoach'),
          reason: 'premise: the older end failed');
      expect(find.text(_notSaved), findsNothing);
      expect(modeWrites(), isEmpty);
      await close(t);
    });
  });

  group('D-10: a later Apply and an older dismissed save', () {
    /// A reopened sheet, Coach Guided applied and saved (the marketplace
    /// opens). The older save is still held.
    Future<void> laterApplySaved(WidgetTester t) async {
      server.holds.remove(_modeKey); // the older save keeps its own hold
      await openSheet(t, 'Self Guided', 'Coach Guided');
      await tapApply(t);
      await settle(t);
      expect(modeWrites().map((w) => w.row['coaching_mode']), ['coach_guided'],
          reason: 'premise: the later Apply saved its mode');
      expect(find.text('marketplace'), findsOneWidget, reason: 'premise');
    }

    testWidgets(
        'THE defect: the coaching ended, the sheet swiped away while the mode '
        'is saved, a later Apply saved Coach Guided, then the older save '
        'fails: it is not said', (t) async {
      await openSettings(t);
      final mode = hold(_modeKey);
      await endOut(t).then((end) => end.complete());
      await settle(t);
      expect(modeWrites(), hasLength(1), reason: 'premise: the save is out');
      await dismiss(t);
      await laterApplySaved(t);
      server.fails.add(_modeKey);
      await answer(t, mode);
      expect(origins(), contains('CoachingModeSheet.apply.setMode'),
          reason: 'premise: the older save failed');
      expect(find.text(_notSaved), findsNothing,
          reason: 'THE defect (D-10): said after the newer choice was saved');
      await close(t);
    });

    testWidgets(
        'THE defect: the sheet swiped away while the coaching is ended, the '
        'switch finished for it, a later Apply saved Coach Guided, then the '
        'older save fails: it is not said', (t) async {
      await openSettings(t);
      final mode = hold(_modeKey);
      final end = await endOut(t);
      await dismiss(t);
      await answer(t, end);
      expect(modeWrites(), hasLength(1),
          reason: 'premise: the dismissed sheet\'s save is out');
      await laterApplySaved(t);
      server.fails.add(_modeKey);
      await answer(t, mode);
      expect(origins(), contains('CoachingModeSheet.apply.setMode'),
          reason: 'premise: the older save failed');
      expect(find.text(_notSaved), findsNothing,
          reason: 'THE defect (D-10): said after the newer choice was saved');
      await close(t);
    });
  });

  group('D-11: the coaches read answers while the sheet animates out', () {
    /// Self Guided picked, the coaches read again and held, Apply tapped.
    Future<Completer<void>> coachesOut(WidgetTester t) async {
      await openSettings(t);
      await openSheet(t, 'Coach Guided', 'Self Guided');
      final held = hold(_coachesKey);
      ProviderScope.containerOf(t.element(sheet), listen: false)
          .invalidate(myCoachesProvider);
      server.seen.clear();
      server.answered.clear();
      await settle(t);
      expect(server.seen.map((r) => r.key), [_coachesKey],
          reason: 'premise: the coaches are being read');
      expect(server.answered, isEmpty, reason: 'premise: and held');
      await tapApply(t);
      expect(endDialog, findsNothing, reason: 'premise: Apply waits for them');
      return held;
    }

    testWidgets(
        'THE defect: the sheet is swiped away and still animating out when '
        'the coaches answer: no "End coaching" dialog', (t) async {
      final held = await coachesOut(t);
      popSheet(t);
      await t.pump();
      held.complete();
      await drain(t);
      expect(server.answered.map((r) => r.key), contains(_coachesKey),
          reason: 'premise: the coaches were read');
      expect(sheet, findsOneWidget,
          reason: 'premise: the sheet was still animating out');
      expect(endDialog, findsNothing,
          reason: 'THE defect (D-11): a dismissed sheet asked to end coaching');
      await settle(t);
      expect(endDialog, findsNothing);
      expect(sheet, findsNothing);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(server.writes(), isEmpty);
      await close(t);
    });

    testWidgets('control: not dismissed, the dialog opens', (t) async {
      final held = await coachesOut(t);
      await answer(t, held);
      expect(endDialog, findsOneWidget);
      await t.tap(find.text('Keep my coach'));
      await settle(t);
      expect(sheet, findsOneWidget);
      expect(server.writes(), isEmpty);
      await close(t);
    });

    testWidgets(
        'control (left as it was): a page opened over the sheet while the '
        'coaches are read: the dialog still opens', (t) async {
      final held = await coachesOut(t);
      unawaited(Navigator.of(t.element(sheet)).push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('over the sheet')))));
      await settle(t);
      await answer(t, held);
      expect(endDialog, findsOneWidget);
      await t.tap(find.text('Keep my coach'));
      await settle(t);
      expect(find.text('over the sheet'), findsOneWidget);
      expect(server.writes(), isEmpty);
      await close(t);
    });
  });
}
