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

// Mission 27 · B6b · B6-F1 (REVIEW_B6), the coaching mode sheet: B6 marked
// a later Apply as the newest save when its save STARTED. A later save that
// then failed without a word (its sheet swiped away, its Apply ended no
// coaching: D-09's pinned silence) still hid an older Apply's failure
// although that Apply had ENDED the coaching: the member was left
// coach-guided with no coach, and nothing was said (FIXR5 R1's defect state).
//
// A later Apply now hides an older failure only once its save landed, or its
// own failure was said. D-09's silence for the later save itself is kept. No
// new wording: the existing "Could not save coaching mode." only.
//
// MOCKED: support/member_switch_server.dart (real auth; a request can be held
// or failed). Harness: m27_b6_b5f1_newest_save_test.dart's, copied.
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission27/implementations/B6b_review_fixes/before/
// (logs/FF_f1_settings_before.log).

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

  /// A later Apply, on a reopened sheet (its row labelled [row]): [choose]
  /// applied with no coach to end, its save held, then its sheet swiped away
  /// while it saves.
  Future<Completer<void>> laterSaveOutDismissed(WidgetTester t, String choose,
      {String row = 'Self Guided'}) async {
    server.holds.remove(_modeKey); // the older save keeps its own hold
    await openSheet(t, row, choose);
    final later = hold(_modeKey);
    await tapApply(t);
    expect(endDialog, findsNothing, reason: 'premise: no coaching to end');
    expect(modeWrites(), hasLength(1),
        reason: 'premise: the later save is out');
    await dismiss(t);
    return later;
  }

  /// Apply #2, on a reopened sheet: AI Guided, "End & switch" confirmed (the
  /// coaching is still listed), its save held. [finishLater]: its sheet swiped
  /// away while the end was out, so its `_finishDismissed` starts the save;
  /// otherwise swiped away while its save is out.
  Future<Completer<void>> laterEndedSaveOut(WidgetTester t,
      {required bool finishLater}) async {
    server.holds.remove(_modeKey); // the older save keeps its own hold
    await openSheet(t, 'Self Guided', 'AI Guided');
    final end = hold(_endKey);
    await tapApply(t);
    expect(endDialog, findsOneWidget, reason: 'premise: still coached');
    await t.tap(find.text('End & switch'));
    await settle(t, 4);
    expect(server.writes('coach_client_relationships'), hasLength(1),
        reason: 'premise: the later end is out');
    final later = hold(_modeKey);
    if (finishLater) {
      await dismiss(t);
      await answer(t, end);
    } else {
      await answer(t, end);
      await dismiss(t);
    }
    expect(origins(), isNot(contains('CoachingModeSheet.apply.cancelCoach')),
        reason: 'premise: the later end landed');
    expect(modeWrites().map((w) => w.row['coaching_mode']), ['ai_guided'],
        reason: 'premise: the later save is out');
    return later;
  }

  /// The coaching is over on the server too: the coach lists read none.
  Future<void> noCoachesLeft(WidgetTester t) async {
    server.rows['coach_client_relationships']?.remove(memberA);
    ProviderScope.containerOf(t.element(find.byType(SettingsScreen)),
            listen: false)
        .invalidate(myCoachesProvider);
    await settle(t);
  }

  /// The later save fails: its Apply ended no coaching, so nothing is said
  /// (D-09, left as it was).
  Future<void> laterSaveFailsUnsaid(
      WidgetTester t, Completer<void> later) async {
    server.fails.add(_modeKey);
    await answer(t, later);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the later save failed');
    expect(find.text(_notSaved), findsNothing,
        reason: 'D-09: a dismissed save that ended no coaching is not said');
    reported.clear();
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
    server.fails.add(_modeKey);
    await answer(t, mode);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the older save failed');
    expect(await sentences(t), 1, reason: reason);
    expect(find.byType(SettingsScreen), findsOneWidget);
  }

  /// M28 B6b-F1 (lead ruling, MISSION28_TEST_INTEGRITY_AUDIT): the older
  /// save fails while a later save is out. Its failure is held, not said.
  Future<void> olderSaveFailsHeld(WidgetTester t, Completer<void> mode) async {
    server.fails.add(_modeKey);
    await answer(t, mode);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the older save failed');
    expect(find.text(_notSaved), findsNothing,
        reason: 'M28 B6b-F1: a later save is out, so the older failure is '
            'held, not said');
    expect(find.byType(SettingsScreen), findsOneWidget);
  }

  const said = 'THE defect (B6-F1): the older Apply ended the coaching, its '
      'save failed, and a later save that failed unsaid hid it';

  for (final finishPath in [false, true]) {
    final how = finishPath
        ? 'swiped away while the coaching was ended'
        : 'swiped away while the mode was saved';
    group('B6-F1, the coaching ended, the sheet $how', () {
      testWidgets(
          'THE defect: a later Apply saved Coach Guided, its sheet swiped '
          'away, that save fails unsaid, then the older save fails: it is '
          'said, once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOutDismissed(t, 'Coach Guided');
        await laterSaveFailsUnsaid(t, later);
        await olderSaveFails(t, mode, reason: said);
        await close(t);
      });

      testWidgets(
          'THE defect: no coach left, a later Apply saved AI Guided, its sheet '
          'swiped away, that save fails unsaid, then the older save fails: it '
          'is said, once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        await noCoachesLeft(t);
        final later = await laterSaveOutDismissed(t, 'AI Guided');
        await laterSaveFailsUnsaid(t, later);
        await olderSaveFails(t, mode, reason: said);
        await close(t);
      });

      testWidgets(
          'control: a later Apply saved Coach Guided, its sheet swiped away, '
          'that save lands, then the older save fails: it is not said',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOutDismissed(t, 'Coach Guided');
        await answer(t, later);
        expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')),
            reason: 'premise: the later save landed');
        server.fails.add(_modeKey);
        await answer(t, mode);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the older save failed');
        expect(find.text(_notSaved), findsNothing,
            reason: 'the older failure is superseded by the later save');
        await close(t);
      });

      testWidgets(
          'order (M28 B6b-F1): the older save fails while a later save is '
          'still out: it is held, not said; the later save then lands and it '
          'is dropped', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOutDismissed(t, 'Coach Guided');
        await olderSaveFailsHeld(t, mode);
        server.fails.remove(_modeKey);
        reported.clear();
        await answer(t, later);
        expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')),
            reason: 'premise: the later save landed');
        expect(find.text(_notSaved), findsNothing,
            reason: 'M28 B6b-F1: the later save landed, so the held older '
                'failure is dropped');
        await close(t);
      });

      for (final finishLater in [false, true]) {
        final later = finishLater
            ? 'its sheet swiped away while the coaching was ended again'
            : 'its sheet swiped away while it saves';
        testWidgets(
            'order (M28 B6b-F1): a later Apply ended the coaching again '
            '($later); the older save fails while the later save is still '
            'out: it is held, not said; the later save then lands and it is '
            'dropped', (t) async {
          final mode = await endedSaveOut(t, finishPath: finishPath);
          final second = await laterEndedSaveOut(t, finishLater: finishLater);
          await olderSaveFailsHeld(t, mode);
          server.fails.remove(_modeKey);
          reported.clear();
          await answer(t, second);
          expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')),
              reason: 'premise: the later save landed');
          expect(find.text(_notSaved), findsNothing,
              reason: 'M28 B6b-F1: the later save landed, so the held older '
                  'failure is dropped');
          await close(t);
        });
      }

      testWidgets(
          'three Applies: the newest save lands, then the oldest; the middle '
          'one ended the coaching again and its save fails: it is not said',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final second = await laterEndedSaveOut(t, finishLater: false);
        final third =
            await laterSaveOutDismissed(t, 'Coach Guided', row: 'AI Guided');
        await answer(t, third);
        await answer(t, mode);
        expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')),
            reason: 'premise: the newest and the oldest saves landed');
        server.fails.add(_modeKey);
        await answer(t, second);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the middle save failed');
        expect(find.text(_notSaved), findsNothing,
            reason: 'superseded by the newest save, which landed, whatever '
                'order the older ones settled in');
        await close(t);
      });
    });
  }
}
