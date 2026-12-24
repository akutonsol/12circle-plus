import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/member_switch_server.dart';

// Mission 30 · Workstream B, the coaching mode sheet's held failure (M28
// B6b-F1: an older dismissed Apply's "Could not save coaching mode." is held
// while a later save is out).
//
// Owner decisions (cplus-run/mission19/OWNER_DECISIONS_M19.md §E.5, §E.6;
// docs/decision-log.md 2026-12-21 and 2026-12-24):
// - OD-M28-02 / AQ-4: when the account changes, the held failure is discarded
//   at once. It is not kept, process-wide, until a later save settles.
// - OD-M28-01 Option 4: a hold that lasts 20 seconds gets one notice, exactly
//   "Your coaching change hasn't been confirmed yet.", to the same member
//   through a mounted messenger. No request timeout or cancellation.
// - AQ-1: a newer failure replacing the held one after the notice: no second
//   notice in that hold episode.
// - AQ-2: replaced before the notice: the original timer runs on.
// - AQ-3: no follow-up "confirmed" message; the existing outcomes only.
// - AQ-5: a hold fully cleared, then a later independent failure held: a new
//   episode, with a fresh 20 s timer and its own one notice.
//
// - OD-M28-01 Option 6 (Workstream B extension): a coaching save counts as in
//   flight only until the coaching mode itself is written (the user_profiles
//   PATCH returned its row), not until the plan-sync RPC after it returns.
//   The PATCH and the RPC are held and failed separately here.
//
// Evidence a test can be fooled by is not used alone: a disposed messenger or
// a notice hidden behind another shows nothing either. So the hold itself is
// read (debugCoachingSaveHold), the messenger is checked mounted where a test
// says nothing was shown, and a control shows a sentence through it.
//
// MOCKED: support/member_switch_server.dart (real auth; a request can be
// held or failed). Harness: m28_b6bf1_stale_failure_test.dart's, copied.

const _notSaved = 'Could not save coaching mode.';
const _notice = "Your coaching change hasn't been confirmed yet.";
const _endKey = 'PATCH coach_client_relationships:$memberA';
const _modeKey = 'PATCH user_profiles:$memberA';

/// Coach Guided's plan sync, sent only once its mode PATCH has returned rows.
const _syncKey = 'POST deactivate_self_generated_plan:$memberA';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    watchAuthChanges();
  });

  void seed() {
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
  }

  ({bool held, bool timing, bool listening}) hold0() =>
      (held: false, timing: false, listening: false);

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    expect(debugCoachingSaveHold(), hold0(),
        reason: 'premise: no hold left over from an earlier test');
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
  /// app's AccountScope; without it the page (and its messenger) survives a
  /// change of account.
  Future<void> openSettings(WidgetTester t, {bool scoped = true}) async {
    seed();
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

  Future<Completer<void>> endOut(WidgetTester t) async {
    await openSheet(t, 'Coach Guided', 'Self Guided');
    final held = hold(_endKey);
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

  /// The texts of the snack bars on screen now.
  List<String> snackTexts() => [
        for (final w in t0Texts(find.descendant(
            of: find.byType(SnackBar), matching: find.byType(Text))))
          w.data ?? '',
      ];

  /// Every snack bar shown from now on, one after the other: each is waited
  /// out, so one queued behind it is counted too (a finder alone sees only
  /// the first).
  Future<List<String>> snacks(WidgetTester t) async {
    final seen = <String>[];
    for (var i = 0; i < 6; i++) {
      await t.pump();
      final now = snackTexts();
      if (now.isEmpty) break;
      expect(now, hasLength(1));
      seen.add(now.single);
      // Its entry, its 4 s on screen and its exit, frame by frame: a snack bar
      // shown inside one long pump only starts its 4 s at the next frame.
      for (var f = 0; f < 70; f++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }
    return seen;
  }

  /// [d] of nothing on screen: sampled every second (a snack bar is shown
  /// for 4 s, so none can come and go between two samples).
  Future<void> quiet(WidgetTester t, Duration d, String why) async {
    for (var s = 0; s < d.inSeconds; s++) {
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(SnackBar), findsNothing, reason: '$why (+${s + 1}s)');
    }
  }

  DateTime now(WidgetTester t) => t.binding.clock.now();

  /// To [since] + [d] on the test clock.
  Future<void> until(WidgetTester t, DateTime since, Duration d) async {
    final left = since.add(d).difference(now(t));
    expect(left.isNegative, isFalse, reason: 'test timing: already past');
    await t.pump(left);
  }

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
    expect(debugCoachingSaveHold(), hold0(),
        reason: 'nothing of the hold is left behind');
  }

  /// Apply #1: Self Guided, the coaching ended, the sheet swiped away while
  /// its mode save is held. [finishPath]: swiped away while the coaching was
  /// being ended (`_finishDismissed` starts the save).
  Future<Completer<void>> endedSaveOut(WidgetTester t,
      {bool finishPath = false, bool scoped = true}) async {
    await openSettings(t, scoped: scoped);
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

  /// The mode the Settings row shows now.
  String rowNow() => ['Coach Guided', 'AI Guided', 'Self Guided']
      .firstWhere((m) => find.text(m).evaluate().isNotEmpty);

  /// A later Apply on a reopened sheet: Coach Guided (no coaching to end),
  /// its save held. [dismissed]: its sheet then swiped away; otherwise it
  /// stays OPEN, its Apply a spinner.
  Future<Completer<void>> laterSaveOut(WidgetTester t,
      {required bool dismissed, String row = 'Self Guided'}) async {
    server.holds.remove(_modeKey); // the older save keeps its own hold
    await openSheet(t, row, 'Coach Guided');
    final later = hold(_modeKey);
    await tapApply(t);
    expect(endDialog, findsNothing, reason: 'premise: no coaching to end');
    expect(modeWrites(), hasLength(1),
        reason: 'premise: the later save is out');
    if (dismissed) {
      await dismiss(t);
    } else {
      expect(sheet, findsOneWidget, reason: 'premise: its sheet is open');
    }
    return later;
  }

  /// A later Apply that ended the coaching again (AI Guided, "End & switch"),
  /// its sheet swiped away while it saves, its save held.
  Future<Completer<void>> laterEndedSaveOut(WidgetTester t,
      {String row = 'Self Guided'}) async {
    server.holds.remove(_modeKey);
    await openSheet(t, row, 'AI Guided');
    final end = hold(_endKey);
    await tapApply(t);
    expect(endDialog, findsOneWidget, reason: 'premise: still coached');
    await t.tap(find.text('End & switch'));
    await settle(t, 4);
    final later = hold(_modeKey);
    await answer(t, end);
    await dismiss(t);
    expect(modeWrites().map((w) => w.row['coaching_mode']), ['ai_guided'],
        reason: 'premise: the later save is out');
    return later;
  }

  /// [save] fails while a later save is out, and is held: the test clock's
  /// time when it was (nothing is pumped forward until then).
  Future<DateTime> failsHeld(WidgetTester t, Completer<void> save) async {
    reported.clear();
    server.fails.add(_modeKey);
    save.complete();
    for (var i = 0;
        i < 100 && !origins().contains('CoachingModeSheet.apply.setMode');
        i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    final at = now(t);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the save failed');
    expect(debugCoachingSaveHold(),
        (held: true, timing: debugCoachingSaveHold().timing, listening: true),
        reason: 'premise: its failure is held');
    expect(find.text(_notSaved), findsNothing,
        reason: 'premise (M28 B6b-F1): held, not said');
    server.fails.remove(_modeKey);
    reported.clear();
    return at;
  }

  Future<void> lands(WidgetTester t, Completer<void> later) async {
    reported.clear();
    await answer(t, later);
    expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')),
        reason: 'premise: the later save landed');
  }

  Future<void> fails(WidgetTester t, Completer<void> save) async {
    reported.clear();
    server.fails.add(_modeKey);
    await answer(t, save);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the save failed');
    server.fails.remove(_modeKey);
    reported.clear();
  }

  ScaffoldMessengerState messengerNow(WidgetTester t) =>
      t.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger).first);

  // ───────────────────────── AQ-4: the account changes ─────────────────────

  for (final finishPath in [false, true]) {
    final how = finishPath
        ? 'swiped away while the coaching was ended'
        : 'swiped away while the mode was saved';

    group('AQ-4, A\'s failure is held ($how), the account changes', () {
      testWidgets(
          'THE (scoped, real AccountScope): B signs in: the hold is discarded '
          'at once, while the later save is still out; the tree and its '
          'messenger are replaced; A signs back in before the later save '
          'settles, which then fails unsaid: nothing is said or noticed, to B '
          'or to A, and nothing is thrown', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: true);
        await failsHeld(t, mode);
        final oldMessenger = messengerNow(t);
        expect(debugCoachingSaveHold(),
            (held: true, timing: true, listening: true));

        await t.runAsync(() => signInAs(memberB));
        await t.pump();
        expect(debugCoachingSaveHold(), hold0(),
            reason: 'AQ-4: discarded at the change, record, timer and '
                'listener alike');
        expect(later.isCompleted, isFalse,
            reason: 'premise: the later save has not settled');
        await settle(t);
        expect(oldMessenger.mounted, isFalse,
            reason: 'premise: AccountScope replaced the tree and messenger');
        expect(t.takeException(), isNull);

        await t.runAsync(() => signInAs(memberA));
        await settle(t);
        expect(later.isCompleted, isFalse, reason: 'premise: still out');
        expect(debugCoachingSaveHold(), hold0());

        server.fails.add(_modeKey);
        await answer(t, later);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the later save failed (D-09: unsaid)');
        expect(await snacks(t), isEmpty);
        await quiet(t, const Duration(seconds: 25), 'no notice either');
        await close(t);
      });

      testWidgets(
          'CONTROL (scoped): the same, but the later save lands: nothing is '
          'said, nothing thrown', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: true);
        await failsHeld(t, mode);
        await t.runAsync(() => signInAs(memberB));
        await settle(t);
        expect(debugCoachingSaveHold(), hold0());
        await t.runAsync(() => signInAs(memberA));
        await settle(t);
        await lands(t, later);
        expect(await snacks(t), isEmpty);
        await quiet(t, const Duration(seconds: 25), 'no notice');
        await close(t);
      });

      testWidgets(
          'THE (unscoped: the page and its messenger survive A -> B -> A): '
          'the hold is discarded at B\'s arrival, not when the later save '
          'settles; that save then fails unsaid with A back and the same '
          'messenger mounted: A\'s old failure is NOT said (it would be, '
          'were it kept); a new failure is then said through that messenger',
          (t) async {
        final mode =
            await endedSaveOut(t, finishPath: finishPath, scoped: false);
        final later = await laterSaveOut(t, dismissed: true);
        await failsHeld(t, mode);
        final messenger = messengerNow(t);

        await t.runAsync(() => signInAs(memberB));
        await t.pump();
        expect(debugCoachingSaveHold(), hold0(),
            reason: 'AQ-4: the record itself is gone at the change');
        await settle(t);
        await t.runAsync(() => signInAs(memberA));
        await settle(t);
        expect(debugCoachingSaveHold(), hold0(),
            reason: 'A\'s return does not bring it back');
        expect(identical(messengerNow(t), messenger) && messenger.mounted,
            isTrue,
            reason: 'premise: the same messenger, still able to show');

        server.fails.add(_modeKey);
        await answer(t, later);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the later save failed unsaid (D-09)');
        expect(await snacks(t), isEmpty,
            reason: 'A\'s discarded failure is not said after A -> B -> A');
        await quiet(t, const Duration(seconds: 25), 'nor noticed');

        // CONTROL: the messenger shows what it is given.
        final own = await laterSaveOut(t, dismissed: false, row: rowNow());
        await fails(t, own);
        expect(messenger.mounted, isTrue);
        expect(await snacks(t), [_notSaved],
            reason: 'a failure of A\'s own is still said, once');
        await close(t);
      });
    });
  }

  group('AQ-4, other changes of account', () {
    testWidgets(
        'THE (unscoped): B signs in and stays: nothing is noticed to B at '
        '20 s, nothing said when the later save fails', (t) async {
      final mode = await endedSaveOut(t, scoped: false);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      await t.runAsync(() => signInAs(memberB));
      await t.pump();
      expect(debugCoachingSaveHold(), hold0());
      await until(t, t0, const Duration(seconds: 21));
      expect(find.byType(SnackBar), findsNothing, reason: 'no notice to B');
      expect(messengerNow(t).mounted, isTrue, reason: 'premise');
      server.fails.add(_modeKey);
      await answer(t, later);
      expect(await snacks(t), isEmpty);
      await close(t);
    });

    testWidgets(
        'THE (unscoped): A signs out while a failure is held: discarded; A '
        'signs back in and the later save fails unsaid: nothing is said',
        (t) async {
      final mode = await endedSaveOut(t, scoped: false);
      final later = await laterSaveOut(t, dismissed: true);
      await failsHeld(t, mode);
      await t.runAsync(signOut);
      await t.pump();
      expect(debugCoachingSaveHold(), hold0(),
          reason: 'signing out is a change of account');
      await settle(t);
      await t.runAsync(() => signInAs(memberA));
      await settle(t);
      server.fails.add(_modeKey);
      await answer(t, later);
      expect(await snacks(t), isEmpty);
      await quiet(t, const Duration(seconds: 25), 'no notice');
      await close(t);
    });

    testWidgets(
        'CONTROL (unscoped): the same member\'s session is refreshed (no '
        'change of account): the hold is kept; the later save fails unsaid: '
        'the held failure is said, once', (t) async {
      final mode = await endedSaveOut(t, scoped: false);
      final later = await laterSaveOut(t, dismissed: true);
      await failsHeld(t, mode);
      await t.runAsync(refreshSession);
      await settle(t);
      expect(debugCoachingSaveHold(),
          (held: true, timing: true, listening: true),
          reason: 'a token refresh is not a change of account');
      await fails(t, later);
      expect(await snacks(t), [_notSaved]);
      await close(t);
    });

    testWidgets(
        'THE (scoped): A -> B -> A -> B -> A while held: no exception, the '
        'hold stays discarded, nothing is said when the later save lands',
        (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      await failsHeld(t, mode);
      for (final m in [memberB, memberA, memberB, memberA]) {
        await t.runAsync(() => signInAs(m));
        await settle(t, 3);
        expect(debugCoachingSaveHold(), hold0());
        expect(t.takeException(), isNull);
      }
      await lands(t, later);
      expect(await snacks(t), isEmpty);
      await close(t);
    });
  });

  // ─────────────────── Option 4: the notice, AQ-1, AQ-2, AQ-3, AQ-5 ─────────

  group('Option 4, one notice at 20 s of a hold', () {
    testWidgets(
        'THE: the later save never settles: nothing at 19.9 s; the notice, '
        'exactly, at 20 s; nothing more in 200 s; no failure sentence; when '
        'the later save finally lands nothing follows (AQ-3)', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(milliseconds: 19900));
      expect(find.byType(SnackBar), findsNothing, reason: 'not before 20 s');
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice], reason: 'the notice, at 20 s');
      expect(debugCoachingSaveHold(),
          (held: true, timing: false, listening: true),
          reason: 'the notice does not count as the failure said');
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await quiet(t, const Duration(seconds: 200), 'one notice only');
      await lands(t, later);
      await quiet(t, const Duration(seconds: 25),
          'AQ-3: no "confirmed" message, nothing else');
      await close(t);
    });

    testWidgets(
        'THE: the later save lands at 10 s: no notice and no sentence, then '
        'or later (its timer gone with the hold)', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 10));
      await lands(t, later);
      expect(debugCoachingSaveHold(), hold0());
      await quiet(t, const Duration(seconds: 40), 'no notice, no sentence');
      await close(t);
    });

    testWidgets(
        'THE: the later save, on its open sheet, lands at 10 s (the sheet '
        'closes, the marketplace opens): nothing is said or noticed',
        (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: false);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 10));
      await lands(t, later);
      expect(find.text('marketplace'), findsOneWidget, reason: 'premise');
      await quiet(t, const Duration(seconds: 40), 'nothing');
      await close(t);
    });

    testWidgets(
        'THE: the later save fails on its open sheet at 10 s: its own '
        'failure is said, once; no notice, ever', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: false);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 10));
      await fails(t, later);
      expect(debugCoachingSaveHold(), hold0());
      expect(await snacks(t), [_notSaved]);
      await quiet(t, const Duration(seconds: 30), 'no notice');
      await close(t);
    });

    testWidgets(
        'THE: the later save (swiped away, no coaching ended) fails unsaid '
        'at 10 s (D-09): the held failure is said, once; no notice, ever',
        (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 10));
      await fails(t, later);
      expect(await snacks(t), [_notSaved]);
      await quiet(t, const Duration(seconds: 30), 'no notice');
      await close(t);
    });

    testWidgets(
        'THE (AQ-3): after the notice the later save fails unsaid: the held '
        'failure is said, once, after the notice; nothing else', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice]);
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await fails(t, later);
      expect(await snacks(t), [_notSaved],
          reason: 'the notice did not mark the failure as said');
      await quiet(t, const Duration(seconds: 25), 'nothing more');
      await close(t);
    });

    testWidgets(
        'THE (AQ-3): after the notice the later save fails on its open '
        'sheet: its own failure is said, once; nothing else', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: false);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice]);
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await fails(t, later);
      expect(await snacks(t), [_notSaved]);
      await quiet(t, const Duration(seconds: 25), 'nothing more');
      await close(t);
    });

    testWidgets(
        'CONTROL: one failure with no later save: said at once; no notice',
        (t) async {
      final mode = await endedSaveOut(t);
      await fails(t, mode);
      expect(debugCoachingSaveHold(), hold0(), reason: 'nothing was held');
      expect(await snacks(t), [_notSaved]);
      await quiet(t, const Duration(seconds: 30), 'no notice');
      await close(t);
    });
  });

  group('AQ-1 and AQ-2, a newer failure replaces the held one', () {
    testWidgets(
        'THE (AQ-2): replaced at 10 s: the notice comes at 20 s of the FIRST '
        'hold (not restarted), once; the later save fails unsaid: the newer '
        'failure is said, once', (t) async {
      final mode = await endedSaveOut(t);
      final second = await laterEndedSaveOut(t);
      final third = await laterSaveOut(t, dismissed: true, row: 'AI Guided');
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 10));
      await failsHeld(t, second); // replaces #1 in the same episode
      await until(t, t0, const Duration(milliseconds: 19900));
      expect(find.byType(SnackBar), findsNothing);
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice], reason: 'AQ-2: the original timer');
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await quiet(t, const Duration(seconds: 30), 'once');
      await fails(t, third);
      expect(await snacks(t), [_notSaved]);
      await close(t);
    });

    testWidgets(
        'THE (AQ-1): replaced after the notice: no second notice in that '
        'episode, in 60 s; the later save fails unsaid: said once', (t) async {
      final mode = await endedSaveOut(t);
      final second = await laterEndedSaveOut(t);
      final third = await laterSaveOut(t, dismissed: true, row: 'AI Guided');
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice]);
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await failsHeld(t, second);
      expect(debugCoachingSaveHold(),
          (held: true, timing: false, listening: true),
          reason: 'AQ-1: no new timer for the replacement');
      await quiet(t, const Duration(seconds: 60), 'AQ-1: no second notice');
      await fails(t, third);
      expect(await snacks(t), [_notSaved]);
      await close(t);
    });
  });

  group('AQ-5, a later independent hold is a new episode', () {
    /// #1 ended, #2 (no coaching) and #4 swiped away, #3 ended again: all
    /// out. Episode 1 is #1 held; #2 landing drops it; episode 2 is #3 held
    /// while #4 is out.
    Future<List<Completer<void>>> fourOut(WidgetTester t) async {
      final first = await endedSaveOut(t);
      final second = await laterSaveOut(t, dismissed: true);
      final third = await laterEndedSaveOut(t, row: rowNow());
      final fourth = await laterSaveOut(t, dismissed: true, row: rowNow());
      return [first, second, third, fourth];
    }

    testWidgets(
        'THE: episode 1 dropped at 2 s (before its notice); episode 2 held '
        'soon after: nothing until 20 s of EPISODE 2, then its notice, once',
        (t) async {
      final s = await fourOut(t);
      final t0 = await failsHeld(t, s[0]);
      await until(t, t0, const Duration(seconds: 2));
      await lands(t, s[1]);
      expect(debugCoachingSaveHold(), hold0(), reason: 'episode 1 is over');
      final t1 = await failsHeld(t, s[2]);
      expect(t1.difference(t0) < const Duration(seconds: 19), isTrue,
          reason: 'premise: episode 1\'s 20 s fall inside episode 2');
      await until(t, t1, const Duration(milliseconds: 19900));
      expect(find.byType(SnackBar), findsNothing,
          reason: 'episode 1\'s timer went with it');
      await until(t, t1, const Duration(seconds: 20));
      expect(snackTexts(), [_notice], reason: 'a fresh 20 s timer');
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await quiet(t, const Duration(seconds: 25), 'once');
      await lands(t, s[3]);
      await quiet(t, const Duration(seconds: 10), 'nothing follows');
      await close(t);
    });

    testWidgets(
        'THE: episode 1 has its notice, then is dropped; episode 2 is held: '
        'it has its own notice at 20 s', (t) async {
      final s = await fourOut(t);
      final t0 = await failsHeld(t, s[0]);
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice], reason: 'episode 1\'s notice');
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await lands(t, s[1]);
      expect(debugCoachingSaveHold(), hold0());
      final t1 = await failsHeld(t, s[2]);
      await until(t, t1, const Duration(milliseconds: 19900));
      expect(find.byType(SnackBar), findsNothing);
      await until(t, t1, const Duration(seconds: 20));
      expect(snackTexts(), [_notice],
          reason: 'AQ-5: its own one-time notice opportunity');
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await lands(t, s[3]);
      await quiet(t, const Duration(seconds: 25), 'nothing more');
      await close(t);
    });

    testWidgets(
        'THE: episode 1 is released (its failure said) at 2 s; a new hold '
        'soon after has a fresh 20 s timer, not episode 1\'s', (t) async {
      final first = await endedSaveOut(t);
      final second = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, first);
      await until(t, t0, const Duration(seconds: 2));
      await fails(t, second);
      expect(await snacks(t), [_notSaved], reason: 'released, said once');
      expect(debugCoachingSaveHold(), hold0());
      final third = await laterEndedSaveOut(t, row: rowNow());
      final fourth = await laterSaveOut(t, dismissed: true, row: rowNow());
      final t1 = await failsHeld(t, third);
      expect(t1.difference(t0) < const Duration(seconds: 19), isTrue,
          reason: 'premise: episode 1\'s 20 s fall inside episode 2');
      await until(t, t1, const Duration(milliseconds: 19900));
      expect(find.byType(SnackBar), findsNothing);
      await until(t, t1, const Duration(seconds: 20));
      expect(snackTexts(), [_notice]);
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      await lands(t, fourth);
      await quiet(t, const Duration(seconds: 25), 'nothing more');
      await close(t);
    });
  });

  group('the messenger goes, the member does not', () {
    testWidgets(
        'THE (M28 m12): the app\'s tree is replaced while a failure is held '
        '(same member); the later save fails unsaid: the held failure is not '
        'sent to the disposed messenger; nothing thrown', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      final messenger = messengerNow(t);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      expect(messenger.mounted, isFalse, reason: 'premise');
      expect(debugCoachingSaveHold().held, isTrue,
          reason: 'premise: the same member, still held');
      await until(t, t0, const Duration(seconds: 5));
      server.fails.add(_modeKey);
      await answer(t, later);
      expect(origins(), contains('CoachingModeSheet.apply.setMode'),
          reason: 'premise: the later save failed unsaid');
      expect(t.takeException(), isNull,
          reason: 'nothing shown through a disposed messenger');
      expect(debugCoachingSaveHold(), hold0(), reason: 'released');
      await t.pump(const Duration(seconds: 30));
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets(
        'THE: the app\'s tree is replaced while a failure is held; the 20 s '
        'pass: the notice is not sent to the disposed messenger; nothing '
        'thrown', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSaveOut(t, dismissed: true);
      final t0 = await failsHeld(t, mode);
      final messenger = messengerNow(t);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      expect(messenger.mounted, isFalse, reason: 'premise');
      await until(t, t0, const Duration(seconds: 21));
      expect(t.takeException(), isNull);
      expect(debugCoachingSaveHold(),
          (held: true, timing: false, listening: true),
          reason: 'premise: the timer fired');
      await answer(t, later); // lands: the hold is dropped
      expect(t.takeException(), isNull);
      await close(t);
    });
  });

  // ─────────── Option 6: in flight only until the mode is written ───────────

  Iterable<SeenRequest> syncCalls() =>
      server.seen.where((r) => r.target == 'deactivate_self_generated_plan');

  /// A later Apply (Coach Guided, no coaching to end) whose mode PATCH and
  /// plan-sync RPC are held separately. [patchHeld]: false, the PATCH is
  /// answered at once and only the RPC is held.
  Future<({Completer<void>? patch, Completer<void> sync})> laterSplitOut(
      WidgetTester t,
      {required bool dismissed,
      required bool patchHeld,
      bool noRow = false,
      String row = 'Self Guided'}) async {
    server.holds.remove(_modeKey); // the older save keeps its own hold
    await openSheet(t, row, 'Coach Guided');
    // Decided when the PATCH arrives; the older PATCH arrived long before.
    if (noRow) server.zeroRows.add(_modeKey);
    final patch = patchHeld ? hold(_modeKey) : null;
    final sync = hold(_syncKey);
    await tapApply(t);
    expect(endDialog, findsNothing, reason: 'premise: no coaching to end');
    expect(modeWrites(), hasLength(1), reason: 'premise: the PATCH was sent');
    expect(syncCalls(), patchHeld ? isEmpty : hasLength(1),
        reason: patchHeld
            ? 'premise: no plan sync before the PATCH returns'
            : 'premise: the PATCH returned; its plan sync is out');
    if (dismissed) {
      await dismiss(t);
    } else {
      expect(sheet, findsOneWidget, reason: 'premise: its sheet is open');
    }
    return (patch: patch, sync: sync);
  }

  group('Option 6, the mode PATCH and the plan sync after it', () {
    for (final syncFails in [false, true]) {
      testWidgets(
          'THE: #1 is held while #2\'s PATCH is out; the PATCH lands at 5 s '
          'and the plan sync stays out: the hold is dropped at the write; no '
          'notice at 20 s or in 40 s; the sync then '
          '${syncFails ? 'FAILS: only that is recorded, nothing is said' : 'lands: nothing is said'}',
          (t) async {
        final mode = await endedSaveOut(t);
        final later = await laterSplitOut(t, dismissed: true, patchHeld: true);
        final t0 = await failsHeld(t, mode);
        await until(t, t0, const Duration(seconds: 5));
        later.patch!.complete();
        await settle(t);
        expect(syncCalls(), hasLength(1),
            reason: 'premise: the PATCH returned, its plan sync is out');
        expect(later.sync.isCompleted, isFalse, reason: 'premise');
        expect(debugCoachingSaveHold(), hold0(),
            reason: 'Option 6: dropped at the mode write, timer and listener '
                'with it');
        await until(t, t0, const Duration(seconds: 21));
        expect(find.byType(SnackBar), findsNothing,
            reason: 'no notice for a plan sync still out');
        await quiet(t, const Duration(seconds: 40), 'nothing while it syncs');
        reported.clear();
        if (syncFails) server.fails.add(_syncKey);
        await answer(t, later.sync);
        if (syncFails) {
          expect(origins(), ['CoachingModeNotifier.setMode.planSync'],
              reason: 'premise: the plan sync failed, and only that');
          server.fails.remove(_syncKey);
        } else {
          expect(origins(), isEmpty, reason: 'premise: the sync landed');
        }
        expect(await snacks(t), isEmpty,
            reason: 'no "Could not save coaching mode.", no "confirmed" '
                'message (AQ-3)');
        await quiet(t, const Duration(seconds: 25), 'nothing follows');
        await close(t);
      });
    }

    testWidgets(
        'THE: #1 is held while #2\'s PATCH stays out past 20 s: the notice '
        'still comes at 20 s, once; the PATCH then lands (the sync held): '
        'dropped at the write; the sync lands: nothing more', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSplitOut(t, dismissed: true, patchHeld: true);
      final t0 = await failsHeld(t, mode);
      await until(t, t0, const Duration(milliseconds: 19900));
      expect(find.byType(SnackBar), findsNothing);
      await until(t, t0, const Duration(seconds: 20));
      expect(snackTexts(), [_notice], reason: 'the mode is not yet written');
      expect(await snacks(t), [_notice], reason: 'shown alone, then gone');
      later.patch!.complete();
      await settle(t);
      expect(syncCalls(), hasLength(1), reason: 'premise: the sync is out');
      expect(debugCoachingSaveHold(), hold0(), reason: 'dropped at the write');
      await quiet(t, const Duration(seconds: 25), 'nothing more');
      await answer(t, later.sync);
      await quiet(t, const Duration(seconds: 10), 'AQ-3: nothing follows');
      await close(t);
    });

    testWidgets(
        'THE: #1 is held; #2\'s PATCH FAILS (its sheet swiped away, D-09): '
        'the held failure is said once, as before; no plan sync is sent; no '
        'notice', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSplitOut(t, dismissed: true, patchHeld: true);
      await failsHeld(t, mode);
      await fails(t, later.patch!);
      expect(syncCalls(), isEmpty, reason: 'no write, no sync');
      expect(await snacks(t), [_notSaved]);
      await quiet(t, const Duration(seconds: 30), 'no notice');
      await close(t);
    });

    testWidgets(
        'THE: #1 is held; #2\'s PATCH answers with NO row (not written): the '
        'hold is not dropped at it; the held failure is said once; no plan '
        'sync', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSplitOut(t,
          dismissed: true, patchHeld: true, noRow: true);
      await failsHeld(t, mode);
      reported.clear();
      await answer(t, later.patch!);
      expect(origins(), contains('CoachingModeSheet.apply.setMode'),
          reason: 'premise: a PATCH matching no row is a failed save');
      expect(syncCalls(), isEmpty);
      expect(await snacks(t), [_notSaved],
          reason: 'not dropped as if the mode had been written');
      await quiet(t, const Duration(seconds: 30), 'no notice');
      await close(t);
    });

    testWidgets(
        'THE: #1 is held; #2 on its OPEN sheet: its PATCH lands, the sync is '
        'out: dropped at the write; the sheet keeps saving, as before; the '
        'sync lands: the sheet closes, the marketplace opens; nothing said',
        (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSplitOut(t, dismissed: false, patchHeld: true);
      final t0 = await failsHeld(t, mode);
      later.patch!.complete();
      await settle(t);
      expect(debugCoachingSaveHold(), hold0(), reason: 'dropped at the write');
      expect(sheet, findsOneWidget,
          reason: 'unchanged: the sheet closes when the save returns');
      await until(t, t0, const Duration(seconds: 25));
      expect(find.byType(SnackBar), findsNothing, reason: 'no notice');
      await answer(t, later.sync);
      expect(find.text('marketplace'), findsOneWidget);
      expect(await snacks(t), isEmpty);
      await close(t);
    });

    testWidgets(
        'THE: #2\'s PATCH lands (its sync out), THEN #1 fails: #1 is not '
        'held, not said, not noticed: #2 has landed', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSplitOut(t, dismissed: true, patchHeld: false);
      server.fails.add(_modeKey);
      await answer(t, mode);
      expect(origins(), contains('CoachingModeSheet.apply.setMode'),
          reason: 'premise: #1 failed');
      server.fails.remove(_modeKey);
      expect(debugCoachingSaveHold(), hold0(), reason: 'nothing held');
      await quiet(t, const Duration(seconds: 30), 'nothing said or noticed');
      await answer(t, later.sync);
      expect(await snacks(t), isEmpty);
      await close(t);
    });

    testWidgets(
        'THE (AQ-4 kept): #1 is held while #2\'s PATCH is out; B signs in: '
        'discarded at once; A back; #2\'s PATCH lands and its sync runs: '
        'nothing said or noticed', (t) async {
      final mode = await endedSaveOut(t);
      final later = await laterSplitOut(t, dismissed: true, patchHeld: true);
      await failsHeld(t, mode);
      await t.runAsync(() => signInAs(memberB));
      await t.pump();
      expect(debugCoachingSaveHold(), hold0());
      await settle(t);
      await t.runAsync(() => signInAs(memberA));
      await settle(t);
      later.patch!.complete();
      await settle(t);
      await answer(t, later.sync);
      expect(await snacks(t), isEmpty);
      await quiet(t, const Duration(seconds: 25), 'no notice');
      await close(t);
    });
  });

  group('Option 6, setMode(onWritten:)', () {
    /// [run] with member A's mode notifier, outside any screen, in real time.
    Future<void> withNotifier(
        Future<void> Function(CoachingModeNotifier n) run) async {
      seed();
      final c = ProviderContainer(overrides: [
        clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
      ]);
      addTearDown(c.dispose);
      c.listen(coachingModeNotifierProvider, (_, __) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await run(c.read(coachingModeNotifierProvider.notifier));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    test(
        'once, after the PATCH returned its row and BEFORE the plan sync is '
        'answered', () async {
      await withNotifier((n) async {
        final sync = hold(_syncKey);
        final at = <({int patches, int syncs, bool syncAnswered})>[];
        final save = n.setMode(CoachingMode.coachGuided,
            onWritten: () => at.add((
                  patches: modeWrites().length,
                  syncs: syncCalls().length,
                  syncAnswered: sync.isCompleted,
                )));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(at, [(patches: 1, syncs: 0, syncAnswered: false)],
            reason: 'called at the write, before the sync was even sent');
        sync.complete();
        await save;
        expect(at, hasLength(1), reason: 'once');
        expect(syncCalls(), hasLength(1));
      });
    });

    test('never when the PATCH fails, nor when it matches no row', () async {
      await withNotifier((n) async {
        var called = 0;
        server.fails.add(_modeKey);
        await expectLater(
            n.setMode(CoachingMode.coachGuided, onWritten: () => called++),
            throwsA(anything));
        server.fails.remove(_modeKey);
        server.zeroRows.add(_modeKey);
        await expectLater(
            n.setMode(CoachingMode.coachGuided, onWritten: () => called++),
            throwsA(isA<StateError>()));
        expect(called, 0);
        expect(syncCalls(), isEmpty);
      });
    });
  });
}

/// The [Text] widgets [f] finds.
Iterable<Text> t0Texts(Finder f) =>
    f.evaluate().map((e) => e.widget).whereType<Text>();
