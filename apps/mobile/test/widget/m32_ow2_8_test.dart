import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-2 · sweep_sec finding #8: the Content Center's reads.
//
// - `_refresh` makes five reads in a row (the library, then four summaries)
//   and checked the member once, at the end. When B signed in while the
//   first was out, reads 2–5 went out with B's token, even after the frame.
// - After each write (an enrichment batch of either loop, a graph or
//   intelligence rebuild, the warm-up seed) only `_firstLoad.isCurrent`
//   guarded, which lags the auth client until the screen rebuilds. When B
//   signed in while the write was out and it landed before the next frame,
//   `_refresh` ran as B, and a loop went on to its next PAID batch as B.
//
// Now `_refresh` asks `stoppedFor(owner, …)` after every step, each write
// site asks it after its write, and each loop also stops on
// `stillSignedIn(owner)`, as M27R B1-F9 does. M27T B3b-F5 (closing stops the
// next paid batch) is kept: m27_d02_content_center_landed_test.dart.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are admins. No frame between the switch and the answer.
// HOW TO SEE IT FAIL: exercise_content_center_screen.dart at 58e9fac
// (logs eng_ow2_8_before.*).

const _summaries = {
  'exercise_content_stats',
  'certification_summary',
  'movement_graph_stats',
  'intelligence_stats',
};

bool _libraryRead(Sent s) =>
    s.method == 'GET' &&
    s.table == 'exercises' &&
    s.query.contains('video_variants');

/// Any of the five figures reads.
bool _figures(Sent s) => _libraryRead(s) || _summaries.contains(s.table);

typedef _Site = ({
  String tap,
  String write,
  Object? first,
  Object? last,
  bool loop,
});

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];
  final thrown = <Object>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    thrown.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'admin'},
    ];
    server.tables['exercises'] = [
      {'id': 'ex-1', 'muscle_group': 'Legs', 'equipment': 'None'},
    ];
    server.answers['exercise_content_stats'] = {'published': 1};
    server.answers['certification_summary'] = {'avg_overall': 50};
    server.answers['movement_graph_stats'] = {'nodes': 41, 'edges': 6};
    server.answers['intelligence_stats'] = {
      'profiled': 5,
      'total_exercises': 20,
    };
  });
  tearDown(() {
    resetFailureSink();
    expect(thrown, isEmpty, reason: 'nothing thrown');
  });

  final pages = {'center': () => const ExerciseContentCenterScreen()};

  Future<void> shows(WidgetTester t, String text) =>
      pumpUntil(t, () => find.text(text).evaluate().isNotEmpty,
          what: '"$text" on screen');

  HeldWrite holdFirst(bool Function(Sent) match) {
    final mark = server.log.length;
    Sent? first;
    return HeldWrite(server, (s) {
      if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
      return identical(s, first);
    });
  }

  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: it was answered');
    await settleNoFrame(t, rounds: 20);
  }

  int figuresBy(String who) =>
      server.log.where((s) => s.who == who && _figures(s)).length;

  bool stopped() => reported.any((f) =>
      f.origin.startsWith('ExerciseContentCenterScreen.') &&
      '${f.error}'.contains('the signed-in account changed'));

  Future<void> switchToBNoFrame(WidgetTester t) async {
    await switchNoFrame(t, memberB);
    expect(find.text('Content Center'), findsWidgets,
        reason: "premise: A's screen is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
  }

  // ── `_refresh`: a switch between its steps ───────────────────────────

  /// Opens the center with the first step of its first read held.
  Future<HeldWrite> firstReadHeld(WidgetTester t) async {
    await mountLanded(t, pages);
    final w = holdFirst((s) => _libraryRead(s) && s.who == memberA);
    await t.tap(find.text('open center'));
    await pumpUntil(t, () => w.out, what: 'the library read is out');
    return w;
  }

  testWidgets(
      'THE defect (_refresh): B signs in while its first step is out: steps '
      '2–5 are not read as B, and the stop is recorded', (t) async {
    final w = await firstReadHeld(t);
    await switchToBNoFrame(t);
    await releaseNoFrame(t, w);
    expect(figuresBy(memberB), 0,
        reason: "THE defect (#8): A's refresh read its summaries with B's "
            'token');
    expect(server.log.where((s) => _summaries.contains(s.table)), isEmpty,
        reason: 'and none as A: A is not signed in');
    expect(stopped(), isTrue);
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect (_refresh): B signs in after the frame too (a step of a '
      'later refresh is out, B\'s tree drawn): nothing more is read as B',
      (t) async {
    final w = await firstReadHeld(t);
    await switchTo(t, memberB); // frames drawn: A's screen is gone
    w.gate.complete();
    await settleReal(t, rounds: 12);
    expect(server.log.where((s) => s.who == memberB && _summaries.contains(s.table)),
        isEmpty,
        reason: 'the unmounted screen read its summaries with B\'s token '
            '(its end-of-refresh check came after all five)');
    await unmountLanded(t);
  });

  testWidgets(
      'control (_refresh): no switch, no frame: all five reads go out as A',
      (t) async {
    final w = await firstReadHeld(t);
    await releaseNoFrame(t, w);
    for (final fn in _summaries) {
      expect(server.log.where((s) => s.who == memberA && s.table == fn),
          hasLength(1), reason: fn);
    }
    expect(figuresBy(memberB), 0);
    expect(stopped(), isFalse);
    await settleReal(t);
    await unmountLanded(t);
  });

  // ── After each write ─────────────────────────────────────────────────

  final sites = <String, _Site>{
    '_enrichAll (content batches)': (
      tap: 'Enrich 1 with AI',
      write: 'enrich-exercise-content',
      first: {'updated': 1, 'failed': 0, 'remaining_stubs': 5},
      last: {'updated': 1, 'failed': 0, 'remaining_stubs': 0},
      loop: true,
    ),
    'AI-enrich full profiles (intelligence batches)': (
      tap: 'AI-enrich full profiles',
      write: 'enrich-exercise-intelligence',
      first: {'updated': 7, 'failed': 0, 'remaining_drafts': 5},
      last: {'updated': 7, 'failed': 0, 'remaining_drafts': 0},
      loop: true,
    ),
    'rebuild the movement graph': (
      tap: 'Rebuild',
      write: 'rebuild_movement_graph',
      first: {'nodes': 97, 'edges': 6},
      last: {'nodes': 97, 'edges': 6},
      loop: false,
    ),
    'seed the warm-up library': (
      tap: 'Seed warm-up library',
      write: 'seed_warmup_library',
      first: {'warmup_edges': 3},
      last: {'warmup_edges': 3},
      loop: false,
    ),
    'rebuild the intelligence layer': (
      tap: 'Rebuild',
      write: 'rebuild_exercise_intelligence',
      first: {'profiles': 7},
      last: {'profiles': 7},
      loop: false,
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      int writes() => server.to(site.write).length;

      Future<HeldWrite> start(WidgetTester t) async {
        server.answers[site.write] = site.first;
        await mountLanded(t, pages);
        await openPage(t, 'center');
        await shows(t, site.tap);
        final w = holdA(server, 'POST', site.write);
        final f = find.text(site.tap);
        final button =
            site.write == 'rebuild_exercise_intelligence' ? f.last : f.first;
        await runZonedGuarded<Future<void>>(
            () => t.tap(button), (e, _) => thrown.add(e));
        await pumpUntil(t, () => w.out, what: 'the write is out');
        server.answers[site.write] = site.last;
        return w;
      }

      testWidgets(
          'THE defect: B signs in while the write is out, it lands before the '
          'next frame: nothing is read or sent as B, and the stop is recorded',
          (t) async {
        final w = await start(t);
        await switchToBNoFrame(t);
        await releaseNoFrame(t, w);
        expect(figuresBy(memberB), 0,
            reason: "THE defect (#8): A's screen read the figures with B's "
                'token after its write landed');
        expect(writes(), 1,
            reason: 'no further batch, as B or anyone: only the one in flight');
        expect(stopped(), isTrue);
        await settleReal(t);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      if (site.loop) {
        testWidgets(
            'THE defect: B signs in while the post-batch figures read is out: '
            'no further PAID batch starts as B, nothing more is read as B',
            (t) async {
          final w = await start(t);
          server.answers[site.write] = site.first; // more to do
          final figures = holdFirst((s) => _libraryRead(s) && s.who == memberA);
          await releaseLanded(t, w);
          expect(figures.out, isTrue, reason: 'premise: the figures read');
          expect(figures.answered, isFalse, reason: 'premise: held');
          expect(writes(), 1, reason: 'premise: one batch so far');
          await switchToBNoFrame(t);
          await releaseNoFrame(t, figures);
          expect(writes(), 1,
              reason: 'THE defect (#8): the loop sent its next paid batch '
                  "with B's token");
          expect(figuresBy(memberB), 0);
          expect(stopped(), isTrue);
          await settleReal(t);
          expect(t.takeException(), isNull);
          await unmountLanded(t);
        });
      }

      testWidgets(
          'control: no switch, no frame: the figures are read again as A'
          '${site.loop ? ' and the next batch starts' : ''}', (t) async {
        final w = await start(t);
        final ofA = server.log
            .where((s) => s.who == memberA && _libraryRead(s))
            .length;
        await releaseNoFrame(t, w);
        expect(
            server.log
                .where((s) => s.who == memberA && _libraryRead(s))
                .length,
            // OW-2 fix round 1 (QA note 3): exact, not greaterThan: one
            // re-read after each batch (two batches) or after the one write.
            ofA + (site.loop ? 2 : 1),
            reason: 'its own re-read, sent without a frame');
        if (site.loop) expect(writes(), 2, reason: 'the next batch, as A');
        expect(figuresBy(memberB), 0);
        expect(stopped(), isFalse);
        await settleReal(t);
        await unmountLanded(t);
      });
    });
  }

  // ── OW-2 fix round 1 (UX finding 2): A -> B -> A, the same State ──────
  //
  // A stop returned before its busy flag was cleared. Under AccountScope
  // A -> B -> A remounts the screen on the next frame; with no AccountScope
  // (no frame while B is in) the same State is kept for A, and Rebuild stayed
  // busy for good. HOW TO SEE IT FAIL: drop the `_graphBusy = false` in the
  // rebuild's stop.

  testWidgets(
      'A -> B -> A, no frame while B is in, no AccountScope (the same State '
      'kept): Rebuild (movement graph) is not left busy for A', (t) async {
    server.answers['rebuild_movement_graph'] = {'nodes': 97, 'edges': 6};
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(ProviderScope(child: LandedApp(pages: pages)));
    await settleReal(t);
    await openPage(t, 'center');
    await shows(t, 'Rebuild');
    final screen = t.state(find.byType(ExerciseContentCenterScreen));
    final w = holdA(server, 'POST', 'rebuild_movement_graph');
    await runZonedGuarded<Future<void>>(
        () => t.tap(find.text('Rebuild').first), (e, _) => thrown.add(e));
    await pumpUntil(t, () => w.out, what: 'the rebuild is out');
    await switchToBNoFrame(t);
    await releaseNoFrame(t, w);
    expect(stopped(), isTrue, reason: 'premise: stopped while B was in');
    await switchNoFrame(t, memberA);
    await settleReal(t);
    expect(identical(t.state(find.byType(ExerciseContentCenterScreen)), screen),
        isTrue, reason: 'premise: the same State, not a new screen');
    expect(server.to('rebuild_movement_graph'), hasLength(1),
        reason: 'premise: the one rebuild so far');
    await runZonedGuarded<Future<void>>(
        () => t.tap(find.text('Rebuild').first), (e, _) => thrown.add(e));
    await settleReal(t);
    expect(server.to('rebuild_movement_graph').where((s) => s.who == memberA),
        hasLength(2),
        reason: 'UX finding 2: the stop left Rebuild busy for good');
    expect(figuresBy(memberB), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── OW-2 fix round 2 ────────────────────────────────────────────────
  // UX F1: the FIRST read stopped by a switch cleared `_loading` with no
  // figures read, so on A -> B -> A (no frame while B is in, the same State)
  // A saw zeros and "Library complete" as if they were figures. A stopped
  // first read is now "not loaded" and is read again, as A, at the next
  // build. HOW TO SEE IT FAIL: in `left()`, clear `_loading` unconditionally
  // again (logs eng_ow2r2_before_ux).
  //
  // Security note 4: a library read that FAILED after the switch went to the
  // `catch`, which checked only `isCurrent` (it lags): it recorded the error,
  // set `_statsError` and logged "Failed to load stats." into the old tree.
  // Checked BEFORE any frame: the screen's element is still clean (a switch
  // alone does not dirty it). HOW TO SEE IT FAIL: drop the `left()` check in
  // the catch (logs eng_ow2r2_before_catch).

  testWidgets(
      'fix round 2 (UX F1): A -> B -> A while the FIRST read is out, no frame '
      'while B is in, no AccountScope: A gets no zeros or "Library complete"; '
      'the figures are read again as A and shown', (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(ProviderScope(child: LandedApp(pages: pages)));
    await settleReal(t);
    final w = holdFirst((s) => _libraryRead(s) && s.who == memberA);
    await t.tap(find.text('open center'));
    await pumpUntil(t, () => w.out, what: 'the first library read is out');
    final screen = t.state(find.byType(ExerciseContentCenterScreen));
    await switchToBNoFrame(t);
    await releaseNoFrame(t, w);
    expect(stopped(), isTrue, reason: 'premise: stopped while B was in');
    expect(figuresBy(memberB), 0, reason: 'premise');
    final libraryOfA = server.log
        .where((s) => _libraryRead(s) && s.who == memberA)
        .length;
    await switchNoFrame(t, memberA);
    await settleReal(t, rounds: 12);
    expect(identical(t.state(find.byType(ExerciseContentCenterScreen)), screen),
        isTrue, reason: 'premise: the same State, not a new screen');
    expect(find.text('Library complete'), findsNothing,
        reason: 'UX F1: a stopped first read was drawn as zero figures');
    expect(
        server.log.where((s) => _libraryRead(s) && s.who == memberA).length,
        libraryOfA + 1,
        reason: 'the stopped first read is read again, as A, once');
    for (final fn in _summaries) {
      expect(server.log.where((s) => s.table == fn && s.who == memberA),
          hasLength(1), reason: '$fn read as A');
    }
    expect(figuresBy(memberB), 0);
    expect(find.text('Enrich 1 with AI'), findsOneWidget,
        reason: "A's own figures (one stub) are shown");
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'fix round 2 (security note 4): the library read FAILS after B signed '
      'in: nothing recorded, set or logged into the old tree (clean before '
      'any frame); the stop is recorded', (t) async {
    server.failing = (s) => _libraryRead(s) && s.who == memberA;
    final w = await firstReadHeld(t);
    await t.pump(); // the read's own setState drawn, A still signed in
    final screen = t.element(find.byType(ExerciseContentCenterScreen));
    await switchToBNoFrame(t);
    expect(screen.dirty, isFalse, reason: 'premise: a switch alone does not '
        'dirty the screen before a frame');
    await releaseNoFrame(t, w);
    expect(screen.dirty, isFalse,
        reason: 'security note 4: the failure was set (setState: '
            '_statsError, "Failed to load stats.") into the tree B is on');
    expect(
        reported.where((f) =>
            f.origin == 'ExerciseContentCenterScreen.refresh' &&
            !'${f.error}'.contains('the signed-in account changed')),
        isEmpty,
        reason: "A's read failure is not recorded as this tree's failure");
    expect(stopped(), isTrue, reason: 'the stop is recorded');
    expect(figuresBy(memberB), 0);
    await settleReal(t);
    expect(find.textContaining('Failed to load stats.'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (fix round 2): no switch, no frame: the failed library read is '
      'recorded and set (dirty before the frame), and said', (t) async {
    server.failing = (s) => _libraryRead(s) && s.who == memberA;
    final w = await firstReadHeld(t);
    await t.pump(); // the read's own setState drawn
    final screen = t.element(find.byType(ExerciseContentCenterScreen));
    expect(screen.dirty, isFalse, reason: 'premise');
    await releaseNoFrame(t, w);
    expect(screen.dirty, isTrue,
        reason: 'the probe sees a real setState before any frame');
    expect(
        reported.where((f) => f.origin == 'ExerciseContentCenterScreen.refresh'),
        hasLength(1));
    expect(stopped(), isFalse);
    await settleReal(t);
    expect(find.textContaining('Failed to load stats.'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });
}
