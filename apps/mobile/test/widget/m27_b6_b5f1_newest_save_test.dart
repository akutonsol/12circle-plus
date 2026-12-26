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

// Mission 27 · B6 · B5-F1 (REVIEW_B5), the coaching mode sheet: B5's D-10
// made the newest Apply TAPPED decide whether an older dismissed sheet's
// failed save is said. A later Apply that saved nothing ("Keep my coach", its
// sheet swiped away while the coaches were read: still animating out, or
// gone) then hid an older Apply's failure although that Apply had ENDED the
// coaching: the member was left coach-guided with no coach, and nothing was
// said (FIXR5 R1's own defect state).
//
// An older failure is now silenced only when a later Apply itself started a
// save (which supersedes it), as in B5's D-10 tests. The D-08 sentence (the
// end itself failed, the coaching stays) keeps B5's rule. No new wording: the
// existing "Could not save coaching mode." only.
//
// MOCKED: support/member_switch_server.dart (real auth; a request can be held
// or failed). Harness: m27_b5_coaching_mode_sheet_test.dart's, copied.
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission27/implementations/B6_a11y_d10/before/
// (logs/FF_b5f1_settings_before.log).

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

  /// Apply #1: Self Guided, the coaching ended ("End & switch" answered),
  /// the sheet swiped away while its mode save is held. [finishPath]: swiped
  /// away while the coaching was being ended, so the dismissed sheet's
  /// `_finishDismissed` starts the save; otherwise the sheet was open when
  /// the save started.
  Future<Completer<void>> endedSaveOut(WidgetTester t,
      {required bool finishPath}) async {
    await openSettings(t);
    final mode = hold(_modeKey);
    if (finishPath) {
      final end = await endOut(t);
      await dismiss(t);
      await answer(t, end);
    } else {
      await endOut(t).then((end) => end.complete());
      await settle(t);
      await dismiss(t);
    }
    expect(origins(), isNot(contains('CoachingModeSheet.apply.cancelCoach')),
        reason: 'premise: the coaching ended');
    expect(modeWrites(), hasLength(1), reason: 'premise: the save is out');
    return mode;
  }

  /// Every "Could not save coaching mode." shown from now on, one after the
  /// other: each is waited out, so one queued behind it is counted too (a
  /// finder alone sees only the first). As m28_b6bf1_stale_failure_test's
  /// (M32 M27T · REVIEW_B6b F7).
  Future<int> sentences(WidgetTester t) async {
    var n = 0;
    for (var i = 0; i < 4; i++) {
      await t.pump();
      if (find.text(_notSaved).evaluate().isEmpty) break;
      expect(find.text(_notSaved), findsOneWidget);
      n++;
      await t.pump(const Duration(seconds: 5)); // its time on screen
      await t.pump(const Duration(seconds: 1)); // its exit
      await t.pump(const Duration(seconds: 1)); // the next one's entry
    }
    return n;
  }

  /// The older save fails: said once, on Settings.
  Future<void> olderSaveFails(WidgetTester t, Completer<void> mode,
      {required String reason}) async {
    expect(modeWrites(), isEmpty,
        reason: 'premise: the later Apply saved nothing');
    server.fails.add(_modeKey);
    await answer(t, mode);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the older save failed');
    expect(await sentences(t), 1, reason: reason);
    expect(find.byType(SettingsScreen), findsOneWidget);
  }

  /// Apply #2, on a reopened sheet: AI Guided, "Keep my coach".
  Future<void> laterKeepsCoach(WidgetTester t) async {
    await openSheet(t, 'Self Guided', 'AI Guided');
    await tapApply(t);
    expect(endDialog, findsOneWidget, reason: 'premise: still coached');
    await t.tap(find.text('Keep my coach'));
    await settle(t);
    await dismiss(t);
  }

  /// Apply #2, on a reopened sheet: AI Guided, the coaches read held.
  Future<Completer<void>> laterCoachesOut(WidgetTester t) async {
    await openSheet(t, 'Self Guided', 'AI Guided');
    final held = hold(_coachesKey);
    server.seen.clear();
    server.answered.clear();
    ProviderScope.containerOf(t.element(sheet), listen: false)
        .invalidate(myCoachesProvider);
    await settle(t);
    expect(server.seen.map((r) => r.key), contains(_coachesKey),
        reason: 'premise: the coaches are being read');
    expect(server.answered.map((r) => r.key), isNot(contains(_coachesKey)),
        reason: 'premise: and held');
    await tapApply(t);
    expect(endDialog, findsNothing, reason: 'premise: Apply waits for them');
    return held;
  }

  const said = 'THE defect (B5-F1): the older Apply ended the coaching, its '
      'save failed, and a later Apply that saved nothing hid it';

  for (final finishPath in [false, true]) {
    final how = finishPath
        ? 'swiped away while the coaching was ended'
        : 'swiped away while the mode was saved';
    group('B5-F1, the coaching ended, the sheet $how', () {
      testWidgets(
          'THE defect: a later Apply kept the coach, then the older save '
          'fails: it is said, once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        await laterKeepsCoach(t);
        await olderSaveFails(t, mode, reason: said);
        await close(t);
      });

      testWidgets(
          'THE defect: a later Apply\'s sheet swiped away while its coaches '
          'were read, and gone when they answered, then the older save '
          'fails: it is said, once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final coaches = await laterCoachesOut(t);
        await dismiss(t);
        await answer(t, coaches);
        expect(endDialog, findsNothing, reason: 'premise');
        await olderSaveFails(t, mode, reason: said);
        await close(t);
      });

      testWidgets(
          'THE defect: a later Apply\'s sheet still animating out when its '
          'coaches answered (D-11), then the older save fails: it is said, '
          'once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final coaches = await laterCoachesOut(t);
        popSheet(t);
        await t.pump();
        coaches.complete();
        await drain(t);
        expect(sheet, findsOneWidget,
            reason: 'premise: the sheet was still animating out');
        expect(endDialog, findsNothing, reason: 'premise: D-11');
        await settle(t);
        expect(sheet, findsNothing, reason: 'premise');
        await olderSaveFails(t, mode, reason: said);
        await close(t);
      });

      testWidgets(
          'control (as D-10): a later Apply saved Coach Guided, then the '
          'older save fails: it is not said', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        server.holds.remove(_modeKey); // the older save keeps its own hold
        await openSheet(t, 'Self Guided', 'Coach Guided');
        await tapApply(t);
        await settle(t);
        expect(
            modeWrites().map((w) => w.row['coaching_mode']), ['coach_guided'],
            reason: 'premise: the later Apply saved its mode');
        server.seen.clear();
        server.fails.add(_modeKey);
        await answer(t, mode);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the older save failed');
        expect(find.text(_notSaved), findsNothing);
        await close(t);
      });

      testWidgets(
          'control: a later Apply ended the coaching and was swiped away, its '
          'own save started after (as the dismissed sheet finishes it), then '
          'the older save fails: it is not said', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        server.holds.remove(_modeKey); // the older save keeps its own hold
        await openSheet(t, 'Self Guided', 'AI Guided');
        final end = hold(_endKey);
        await tapApply(t);
        await t.tap(find.text('End & switch'));
        await settle(t, 4);
        expect(server.writes('coach_client_relationships'), hasLength(1),
            reason: 'premise: the later end is out');
        await dismiss(t);
        await answer(t, end);
        expect(modeWrites().map((w) => w.row['coaching_mode']), ['ai_guided'],
            reason: 'premise: the later Apply\'s save started, after its '
                'sheet was gone');
        server.fails.add(_modeKey);
        await answer(t, mode);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the older save failed');
        expect(find.text(_notSaved), findsNothing);
        await close(t);
      });

      testWidgets(
          'control: a later Apply started its save and that save fails too: '
          'the later sheet says it; the older failure is not said again',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        server.holds.remove(_modeKey);
        await openSheet(t, 'Self Guided', 'Coach Guided');
        final later = hold(_modeKey);
        await tapApply(t);
        expect(modeWrites(), hasLength(1),
            reason: 'premise: the later save is out');
        server.fails.add(_modeKey);
        await answer(t, later);
        expect(find.text(_notSaved), findsOneWidget,
            reason: 'premise: the later sheet says its own');
        expect(sheet, findsOneWidget, reason: 'premise: it stays open');
        await t.pump(const Duration(seconds: 6));
        await settle(t);
        expect(find.text(_notSaved), findsNothing,
            reason: 'premise: that sentence has gone');
        reported.clear();
        await answer(t, mode);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the older save failed');
        expect(find.text(_notSaved), findsNothing,
            reason: 'the older failure is superseded by the later save');
        await close(t);
      });
    });
  }
}
