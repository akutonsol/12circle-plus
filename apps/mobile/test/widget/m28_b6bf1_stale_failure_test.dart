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

// Mission 28 · B6b-F1 (REVIEW_B6b), the coaching mode sheet: an older
// Apply (the coaching ended, its sheet swiped away) whose mode save failed
// was said at once, even while a later Apply's save was still out. The
// member read it as the later save's failure, then saw that save land (its
// sheet closes; Coach Guided opens the marketplace); or, if the later save
// failed on its open sheet, heard the same sentence twice.
//
// Invariant: a failure of an older Apply is not said once a newer save has
// made it irrelevant. While a later save is out the older failure is held:
// said once if that save fails unsaid (D-09), dropped once it lands or its
// own failure is said. Only to its member, through a messenger still there.
// No new wording: the existing "Could not save coaching mode." only.
//
// MOCKED: support/member_switch_server.dart (real auth; a request can be
// held or failed). Harness: m27_b6b_f1_later_save_unsaid_test.dart's, copied.
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission28/implementations/b6b_f1/before/ (logs/FF_before.log).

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

  /// Every "Could not save coaching mode." shown from now on, one after the
  /// other: each is waited out, so one queued behind it is counted too (a
  /// finder alone sees only the first).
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

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// Apply #1: Self Guided, the coaching ended, the sheet swiped away while
  /// its mode save is held. [finishPath]: swiped away while the coaching was
  /// being ended (`_finishDismissed` starts the save).
  Future<Completer<void>> endedSaveOut(WidgetTester t,
      {required bool finishPath, bool scoped = true}) async {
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
  /// its save held. [finishLater]: its sheet swiped away while the end was
  /// out (its `_finishDismissed` starts the save); otherwise while it saves.
  Future<Completer<void>> laterEndedSaveOut(WidgetTester t,
      {bool finishLater = false, String row = 'Self Guided'}) async {
    server.holds.remove(_modeKey);
    await openSheet(t, row, 'AI Guided');
    final end = hold(_endKey);
    await tapApply(t);
    expect(endDialog, findsOneWidget, reason: 'premise: still coached');
    await t.tap(find.text('End & switch'));
    await settle(t, 4);
    final later = hold(_modeKey);
    if (finishLater) {
      await dismiss(t);
      await answer(t, end);
    } else {
      await answer(t, end);
      await dismiss(t);
    }
    expect(modeWrites().map((w) => w.row['coaching_mode']), ['ai_guided'],
        reason: 'premise: the later save is out');
    return later;
  }

  /// The older save fails while a later one is out: nothing is said yet.
  Future<void> olderFailsHeld(WidgetTester t, Completer<void> mode) async {
    server.fails.add(_modeKey);
    await answer(t, mode);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the older save failed');
    expect(find.text(_notSaved), findsNothing,
        reason: 'THE defect (B6b-F1): said while a later save is still out, '
            'it reads as that save\'s failure');
    server.fails.remove(_modeKey);
    reported.clear();
  }

  Future<void> lands(WidgetTester t, Completer<void> later) async {
    await answer(t, later);
    expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')),
        reason: 'premise: the later save landed');
  }

  Future<void> fails(WidgetTester t, Completer<void> save) async {
    server.fails.add(_modeKey);
    await answer(t, save);
    expect(origins(), contains('CoachingModeSheet.apply.setMode'),
        reason: 'premise: the save failed');
    server.fails.remove(_modeKey);
    reported.clear();
  }

  for (final finishPath in [false, true]) {
    final how = finishPath
        ? 'swiped away while the coaching was ended'
        : 'swiped away while the mode was saved';
    group('B6b-F1, Apply #1 ended the coaching, its sheet $how', () {
      testWidgets(
          'THE: #1 fails while #2\'s open sheet saves: nothing is said; #2 '
          'lands (the marketplace opens): nothing is said, ever', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: false);
        await olderFailsHeld(t, mode);
        expect(sheet, findsOneWidget, reason: 'premise: #2 still saving');
        await lands(t, later);
        expect(find.text('marketplace'), findsOneWidget,
            reason: 'premise: #2 landed and closed its sheet');
        expect(await sentences(t), 0,
            reason: 'the older failure was made irrelevant by #2');
        await close(t);
      });

      testWidgets(
          'THE: #1 fails while #2\'s open sheet saves, then #2 fails on its '
          'open sheet: the sentence is said exactly once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: false);
        await olderFailsHeld(t, mode);
        await fails(t, later);
        expect(sheet, findsOneWidget, reason: 'premise: #2 kept its sheet');
        expect(await sentences(t), 1, reason: 'one sentence, not two queued');
        await close(t);
      });

      testWidgets(
          'THE: #1 fails while #2 (its sheet swiped away) saves: nothing is '
          'said yet; #2 lands: nothing is said', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: true);
        await olderFailsHeld(t, mode);
        await lands(t, later);
        expect(await sentences(t), 0);
        await close(t);
      });

      testWidgets(
          'THE: #1 fails while #2 (its sheet swiped away, no coaching ended) '
          'saves; #2 fails unsaid (D-09): #1\'s failure is said then, once',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: true);
        await olderFailsHeld(t, mode);
        await fails(t, later);
        expect(find.text(_notSaved), findsOneWidget,
            reason: 'the only relevant failure is not suppressed');
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(await sentences(t), 1);
        await close(t);
      });

      testWidgets(
          'THE: #1 fails while #2 (it ended the coaching again, swiped away) '
          'saves; #2 fails and says its own: once in all', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterEndedSaveOut(t);
        await olderFailsHeld(t, mode);
        await fails(t, later);
        expect(await sentences(t), 1, reason: 'one sentence, not two queued');
        await close(t);
      });

      testWidgets(
          'THE: three Applies; #1 and #2 (ended again) fail while #3 saves, '
          '#3 fails unsaid: said once; a fourth unsaid failure says nothing '
          'more', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final second = await laterEndedSaveOut(t);
        final third = await laterSaveOut(t, dismissed: true, row: 'AI Guided');
        await olderFailsHeld(t, mode);
        await olderFailsHeld(t, second);
        await fails(t, third);
        expect(await sentences(t), 1, reason: 'the held sentence, once');
        final fourth = await laterSaveOut(t, dismissed: true, row: rowNow());
        await fails(t, fourth);
        expect(await sentences(t), 0,
            reason: 'a released failure is not said again');
        await close(t);
      });

      testWidgets(
          'THE: four Applies; #1 and #3 (ended again) fail while #4 saves, '
          'then #2 lands (newer than #1, older than #3), then #4 fails '
          'unsaid: #3 is said, once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final second = await laterSaveOut(t, dismissed: true);
        final third = await laterEndedSaveOut(t, row: rowNow());
        final fourth = await laterSaveOut(t, dismissed: true, row: rowNow());
        await olderFailsHeld(t, mode);
        await olderFailsHeld(t, third);
        await lands(t, second);
        expect(find.text(_notSaved), findsNothing,
            reason: '#4 is still out: #3 stays held');
        await fails(t, fourth);
        expect(await sentences(t), 1,
            reason: '#3 ended the coaching after #2 landed: still relevant');
        await close(t);
      });

      testWidgets(
          'THE: three Applies; #1 and #2 fail while #3 saves; #3 lands: '
          'nothing is said', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final second = await laterEndedSaveOut(t);
        final third = await laterSaveOut(t, dismissed: true, row: 'AI Guided');
        await olderFailsHeld(t, mode);
        await olderFailsHeld(t, second);
        await lands(t, third);
        expect(await sentences(t), 0);
        await close(t);
      });

      testWidgets(
          'THE: #1 is held while #2 saves, then member B signs in (the page '
          'and its messenger survive); #2 fails: nothing is said to B, nor later '
          'to A', (t) async {
        final mode =
            await endedSaveOut(t, finishPath: finishPath, scoped: false);
        final later = await laterSaveOut(t, dismissed: true);
        await olderFailsHeld(t, mode);
        await t.runAsync(() => signInAs(memberB));
        await settle(t);
        server.fails.add(_modeKey);
        await answer(t, later);
        expect(origins(), contains('CoachingModeSheet.apply.setMode'),
            reason: 'premise: the later save failed');
        expect(await sentences(t), 0, reason: 'nothing for the wrong account');
        await t.runAsync(() => signInAs(memberA));
        await settle(t);
        final third = await laterSaveOut(t, dismissed: true, row: rowNow());
        await fails(t, third);
        expect(await sentences(t), 0,
            reason: 'the hold went with the account change: not said to A '
                'after an unrelated save');
        await close(t);
      });

      testWidgets(
          'THE: #1 is held while #2 saves, then member B signs in (the '
          'app\'s tree replaced); #2 fails: nothing is said, nothing thrown',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: true);
        await olderFailsHeld(t, mode);
        await t.runAsync(() => signInAs(memberB));
        await settle(t);
        server.fails.add(_modeKey);
        await answer(t, later);
        expect(await sentences(t), 0);
        await close(t);
      });

      testWidgets(
          'THE: #1 is held while #2 saves, then Settings is left; #2 fails '
          'unsaid: #1 is said once (R1 speaks with Settings gone, as before)',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: true);
        await olderFailsHeld(t, mode);
        Navigator.of(t.element(find.byType(SettingsScreen))).pop();
        await settle(t);
        expect(find.byType(SettingsScreen), findsNothing, reason: 'premise');
        await fails(t, later);
        expect(await sentences(t), 1);
        await close(t);
      });

      testWidgets(
          'CONTROL: #1 lands, then #2 fails on its open sheet: said once',
          (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: false);
        await lands(t, mode);
        await fails(t, later);
        expect(sheet, findsOneWidget);
        expect(await sentences(t), 1);
        await close(t);
      });

      testWidgets(
          'CONTROL: reverse order: #2 fails on its open sheet first (said), '
          'then #1 fails: once in all', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: false);
        await fails(t, later);
        await fails(t, mode);
        expect(await sentences(t), 1);
        await close(t);
      });

      testWidgets(
          'CONTROL: #2 lands on its open sheet before #1 fails: nothing is '
          'said', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterSaveOut(t, dismissed: false);
        await lands(t, later);
        expect(find.text('marketplace'), findsOneWidget, reason: 'premise');
        await fails(t, mode);
        expect(await sentences(t), 0);
        await close(t);
      });

      testWidgets(
          'THE: #1 fails while #2 (it ended the coaching again, swiped away '
          'while the end was out) saves; #2 lands: nothing is said', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterEndedSaveOut(t, finishLater: true);
        await olderFailsHeld(t, mode);
        await lands(t, later);
        expect(await sentences(t), 0);
        await close(t);
      });

      testWidgets(
          'CONTROL: #2 (it ended the coaching again, swiped away) fails while '
          'the OLDER #1 save is still out: said at once; #1 then fails: once '
          'in all', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        final later = await laterEndedSaveOut(t);
        await fails(t, later);
        expect(find.text(_notSaved), findsOneWidget,
            reason: 'an older save out does not hold a newer failure');
        await fails(t, mode);
        expect(await sentences(t), 1);
        await close(t);
      });

      testWidgets(
          'CONTROL: #2 asks to end the coaching again, is swiped away while '
          'the end is out, and the end fails (D-08) while the OLDER #1 save '
          'is still out: said at once', (t) async {
        await endedSaveOut(t, finishPath: finishPath);
        server.holds.remove(_modeKey); // #1 keeps its own hold
        await openSheet(t, rowNow(), 'AI Guided');
        final end = hold(_endKey);
        server.fails.add(_endKey);
        await tapApply(t);
        expect(endDialog, findsOneWidget, reason: 'premise: still coached');
        await t.tap(find.text('End & switch'));
        await settle(t, 4);
        await dismiss(t);
        await answer(t, end);
        expect(origins(), contains('CoachingModeSheet.apply.cancelCoach'),
            reason: 'premise: the end failed');
        expect(find.text(_notSaved), findsOneWidget,
            reason: 'D-08 is not held behind an OLDER save');
        await close(t);
      });

      testWidgets('CONTROL: no later save: #1 fails: said once', (t) async {
        final mode = await endedSaveOut(t, finishPath: finishPath);
        await fails(t, mode);
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(await sentences(t), 1);
        await close(t);
      });
    });
  }

  group('B6b-F1, unchanged flows', () {
    testWidgets(
        'CONTROL: a save on the open sheet lands: the sheet closes, nothing is '
        'said', (t) async {
      await openSettings(t);
      server.rows['coach_client_relationships']?.remove(memberA);
      await openSheet(t, 'Coach Guided', 'Coach Guided');
      await tapApply(t);
      await settle(t);
      expect(sheet, findsNothing);
      expect(await sentences(t), 0);
      await close(t);
    });

    testWidgets('CONTROL: "Keep my coach": nothing is sent or said', (t) async {
      await openSettings(t);
      await openSheet(t, 'Coach Guided', 'Self Guided');
      await tapApply(t);
      await t.tap(find.text('Keep my coach'));
      await settle(t);
      expect(server.writes('coach_client_relationships'), isEmpty);
      expect(modeWrites(), isEmpty);
      expect(await sentences(t), 0);
      await close(t);
    });

    testWidgets(
        'CONTROL: a save fails on the open sheet (said once), Apply again '
        'lands: the sheet closes, nothing more is said', (t) async {
      await openSettings(t);
      await openSheet(t, 'Coach Guided', 'Coach Guided');
      final first = hold(_modeKey);
      await tapApply(t);
      await fails(t, first);
      expect(sheet, findsOneWidget);
      expect(await sentences(t), 1);
      server.holds.remove(_modeKey);
      await tapApply(t);
      await settle(t);
      expect(origins(), isNot(contains('CoachingModeSheet.apply.setMode')));
      expect(sheet, findsNothing);
      expect(await sentences(t), 0);
      await close(t);
    });
  });
}
