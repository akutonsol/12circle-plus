import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 33 · PK-7 (survey D13; team/ow2_qa_r3.out note 1, carried in
// team/ow2_qa_r4.out note 2): OW-2's flag clears that no test failed
// without.
//
// When a write or read stops because another account signed in, the stop
// returns with no setState (nothing drawn for B). Under the real AccountScope
// A -> B -> A remounts the screen on the next frame and the flags die with
// it; with no AccountScope and no frame while B is in, the SAME State is kept
// for A, so a flag left set would lock A out for good. Each test below runs
// that A -> B -> A with no AccountScope, confirms the State is the same one,
// and then shows A can use the control again (a second write goes out, as A):
//
// - Content Center `left()`: a LATER read (figures already shown) stopped by
//   the switch must clear `_loading`, or the spinner stays up for good.
// - Content Center `_running`: the in-loop stop and the after-loop stop of
//   "Enrich N with AI".
// - Content Center `_graphBusy` in "Seed warm-up library".
// - Content Center `_intelBusy`: the intelligence "Rebuild", and the in-loop
//   and after-loop stops of "AI-enrich full profiles".
// - Knowledge Review `_busy` in `_finalize`.
//
// (The movement-graph Rebuild, the attribute review and the Review Queue are
// already covered by m32_ow2_8 / m32_ow2_7.)
//
// MOCKED: support/landed_screens.dart's app and server (real auth for A and
// B) mounted under a plain ProviderScope; both are admins. No frame between
// the switches and the answer (switchNoFrame / settleNoFrame).
// HOW TO SEE IT FAIL: each test names the one flag clear it pins; the PK-7
// mutants drop each (cplus-run/autonomous-48h/mission33; the lead runs them).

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

bool _figures(Sent s) => _libraryRead(s) || _summaries.contains(s.table);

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
    // Knowledge Review.
    server.answers['intelligence_review_queue'] = [
      for (final (id, name) in [('ex-1', 'Goblet Squat'), ('ex-2', 'Lunge')])
        {
          'exercise_id': id,
          'name': name,
          'confidence': 70,
          'low_conf_count': 1,
          'status': 'ai_generated',
        }
    ];
    server.answers['attribute_review_state'] = {
      'fatigue_cost': {'confidence': 60, 'review_status': 'pending'},
    };
    server.answers['finalize_intelligence'] = 'approved';
  });
  tearDown(() {
    resetFailureSink();
    expect(thrown, isEmpty, reason: 'nothing thrown');
  });

  final pages = {
    'center': () => const ExerciseContentCenterScreen(),
    'review': () => const IntelligenceReviewScreen(),
  };

  /// The landed app with no AccountScope: nothing is remounted on a switch.
  Future<void> mountBare(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(ProviderScope(child: LandedApp(pages: pages)));
    await settleReal(t);
    expect(find.text('BASE'), findsOneWidget, reason: 'premise');
  }

  Future<void> shows(WidgetTester t, String text) =>
      pumpUntil(t, () => find.text(text).evaluate().isNotEmpty,
          what: '"$text" on screen');

  /// Holds the first request [match] accepts from now on, and only that one.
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

  bool stopped(String origin) => reported.any((f) =>
      f.origin == origin &&
      '${f.error}'.contains('the signed-in account changed'));

  Future<void> tapGuarded(WidgetTester t, Finder f) =>
      runZonedGuarded<Future<void>>(() => t.tap(f), (e, _) => thrown.add(e)) ??
      Future<void>.value();

  int writesBy(String who, String fn) =>
      server.log.where((s) => s.who == who && s.table == fn).length;

  /// B signs in and the held [w] is answered, both with no frame; then A
  /// signs in again (no frame) and frames are drawn. The State of [type] is
  /// the same one throughout.
  Future<void> awayAndBack(WidgetTester t, HeldWrite w, Type type,
      {required String stopOrigin}) async {
    final screen = t.state(find.byType(type));
    await switchNoFrame(t, memberB);
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
    await releaseNoFrame(t, w);
    expect(stopped(stopOrigin), isTrue, reason: 'premise: stopped while B was in');
    await switchNoFrame(t, memberA);
    await settleReal(t);
    expect(identical(t.state(find.byType(type)), screen), isTrue,
        reason: 'premise: the same State, not a new screen');
  }

  /// Opens the Content Center (bare) and waits for A's figures.
  Future<void> openCenter(WidgetTester t) async {
    await mountBare(t);
    await openPage(t, 'center');
    await shows(t, 'Enrich 1 with AI');
  }

  // ── `left()`: `_loading` after a LATER read is stopped ───────────────

  testWidgets(
      'left() (_loading): A -> B -> A while a later refresh is out (figures '
      'already shown): the spinner does not stay up; A\'s figures and Refresh '
      'are back', (t) async {
    await openCenter(t);
    final w = holdFirst((s) => _libraryRead(s) && s.who == memberA);
    await tapGuarded(t, find.byTooltip('Refresh'));
    await pumpUntil(t, () => w.out, what: 'the refresh is out');
    await t.pump(); // the refresh's own setState drawn, A still signed in
    expect(find.text('Enrich 1 with AI'), findsNothing,
        reason: 'premise: loading (the spinner is up)');
    await awayAndBack(t, w, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.refresh');
    expect(find.text('Enrich 1 with AI'), findsOneWidget,
        reason: 'THE gap: the stopped later read left `_loading` set; the '
            'spinner stayed up for good');
    final refresh = t.widget<IconButton>(find.ancestor(
        of: find.byTooltip('Refresh'), matching: find.byType(IconButton)));
    expect(refresh.onPressed, isNotNull, reason: 'Refresh is usable again');
    expect(server.log.where((s) => s.who == memberB && _figures(s)), isEmpty);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── `_running` ───────────────────────────────────────────────────────

  testWidgets(
      '_running (in-loop stop): A -> B -> A while a content batch is out: '
      '"Enrich N with AI" is not left running for A', (t) async {
    server.answers['enrich-exercise-content'] = {
      'updated': 1, 'failed': 0, 'remaining_stubs': 5,
    };
    await openCenter(t);
    final w = holdA(server, 'POST', 'enrich-exercise-content');
    await tapGuarded(t, find.text('Enrich 1 with AI'));
    await pumpUntil(t, () => w.out, what: 'the batch is out');
    await awayAndBack(t, w, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.enrichContent');
    expect(writesBy(memberA, 'enrich-exercise-content'), 1, reason: 'premise');
    expect(find.text('Enriching…'), findsNothing,
        reason: 'THE gap: the in-loop stop left `_running` set');
    server.answers['enrich-exercise-content'] = {
      'updated': 1, 'failed': 0, 'remaining_stubs': 0,
    };
    await tapGuarded(t, find.text('Enrich 1 with AI'));
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'enrich-exercise-content'), 2,
        reason: 'A can run it again, as A');
    expect(writesBy(memberB, 'enrich-exercise-content'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      '_running (after-loop stop): A -> B -> A while the post-batch figures '
      'read is out: "Enrich N with AI" is not left running for A', (t) async {
    server.answers['enrich-exercise-content'] = {
      'updated': 1, 'failed': 0, 'remaining_stubs': 5,
    };
    await openCenter(t);
    final w = holdA(server, 'POST', 'enrich-exercise-content');
    await tapGuarded(t, find.text('Enrich 1 with AI'));
    await pumpUntil(t, () => w.out, what: 'the batch is out');
    final figures = holdFirst((s) => _libraryRead(s) && s.who == memberA);
    await releaseLanded(t, w);
    expect(figures.out, isTrue, reason: 'premise: the post-batch read is out');
    expect(figures.answered, isFalse, reason: 'premise: held');
    // (The body is the refresh's spinner now, so "Enriching…" is not shown.)
    await awayAndBack(t, figures, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.enrichContent');
    expect(writesBy(memberA, 'enrich-exercise-content'), 1,
        reason: 'premise: no further batch');
    expect(find.text('Enriching…'), findsNothing,
        reason: 'THE gap: the after-loop stop left `_running` set');
    server.answers['enrich-exercise-content'] = {
      'updated': 1, 'failed': 0, 'remaining_stubs': 0,
    };
    await tapGuarded(t, find.text('Enrich 1 with AI'));
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'enrich-exercise-content'), 2,
        reason: 'A can run it again, as A');
    expect(writesBy(memberB, 'enrich-exercise-content'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── `_graphBusy` in Seed warm-up library ─────────────────────────────

  testWidgets(
      '_graphBusy (seed warm-up): A -> B -> A while the seed is out: Seed '
      'warm-up library is not left busy for A', (t) async {
    server.answers['seed_warmup_library'] = {'warmup_edges': 3};
    await openCenter(t);
    await shows(t, 'Seed warm-up library');
    final w = holdA(server, 'POST', 'seed_warmup_library');
    await tapGuarded(t, find.text('Seed warm-up library'));
    await pumpUntil(t, () => w.out, what: 'the seed is out');
    await awayAndBack(t, w, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.seedWarmup');
    expect(writesBy(memberA, 'seed_warmup_library'), 1, reason: 'premise');
    await tapGuarded(t, find.text('Seed warm-up library'));
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'seed_warmup_library'), 2,
        reason: 'THE gap: the stop left `_graphBusy` set; the seed stayed '
            'disabled for good');
    expect(writesBy(memberB, 'seed_warmup_library'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── `_intelBusy` ─────────────────────────────────────────────────────

  testWidgets(
      '_intelBusy (intelligence Rebuild): A -> B -> A while the rebuild is '
      'out: it is not left busy for A', (t) async {
    server.answers['rebuild_exercise_intelligence'] = {'profiles': 7};
    await openCenter(t);
    await shows(t, 'Rebuild');
    final w = holdA(server, 'POST', 'rebuild_exercise_intelligence');
    await tapGuarded(t, find.text('Rebuild').last);
    await pumpUntil(t, () => w.out, what: 'the rebuild is out');
    await awayAndBack(t, w, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.rebuildIntelligence');
    expect(writesBy(memberA, 'rebuild_exercise_intelligence'), 1,
        reason: 'premise');
    await tapGuarded(t, find.text('Rebuild').last);
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'rebuild_exercise_intelligence'), 2,
        reason: 'THE gap: the stop left `_intelBusy` set; Rebuild stayed '
            'disabled for good');
    expect(writesBy(memberB, 'rebuild_exercise_intelligence'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      '_intelBusy (in-loop stop): A -> B -> A while an intelligence batch is '
      'out: AI-enrich full profiles is not left busy for A', (t) async {
    server.answers['enrich-exercise-intelligence'] = {
      'updated': 7, 'failed': 0, 'remaining_drafts': 5,
    };
    await openCenter(t);
    await shows(t, 'AI-enrich full profiles');
    final w = holdA(server, 'POST', 'enrich-exercise-intelligence');
    await tapGuarded(t, find.text('AI-enrich full profiles'));
    await pumpUntil(t, () => w.out, what: 'the batch is out');
    await awayAndBack(t, w, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.enrichIntelligence');
    expect(writesBy(memberA, 'enrich-exercise-intelligence'), 1,
        reason: 'premise');
    server.answers['enrich-exercise-intelligence'] = {
      'updated': 7, 'failed': 0, 'remaining_drafts': 0,
    };
    await tapGuarded(t, find.text('AI-enrich full profiles'));
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'enrich-exercise-intelligence'), 2,
        reason: 'THE gap: the in-loop stop left `_intelBusy` set');
    expect(writesBy(memberB, 'enrich-exercise-intelligence'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      '_intelBusy (after-loop stop): A -> B -> A while the post-batch figures '
      'read is out: AI-enrich full profiles is not left busy for A',
      (t) async {
    server.answers['enrich-exercise-intelligence'] = {
      'updated': 7, 'failed': 0, 'remaining_drafts': 5,
    };
    await openCenter(t);
    await shows(t, 'AI-enrich full profiles');
    final w = holdA(server, 'POST', 'enrich-exercise-intelligence');
    await tapGuarded(t, find.text('AI-enrich full profiles'));
    await pumpUntil(t, () => w.out, what: 'the batch is out');
    final figures = holdFirst((s) => _libraryRead(s) && s.who == memberA);
    await releaseLanded(t, w);
    expect(figures.out, isTrue, reason: 'premise: the post-batch read is out');
    expect(figures.answered, isFalse, reason: 'premise: held');
    await awayAndBack(t, figures, ExerciseContentCenterScreen,
        stopOrigin: 'ExerciseContentCenterScreen.enrichIntelligence');
    expect(writesBy(memberA, 'enrich-exercise-intelligence'), 1,
        reason: 'premise: no further batch');
    server.answers['enrich-exercise-intelligence'] = {
      'updated': 7, 'failed': 0, 'remaining_drafts': 0,
    };
    await tapGuarded(t, find.text('AI-enrich full profiles'));
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'enrich-exercise-intelligence'), 2,
        reason: 'THE gap: the after-loop stop left `_intelBusy` set');
    expect(writesBy(memberB, 'enrich-exercise-intelligence'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── Knowledge Review `_finalize` ─────────────────────────────────────

  testWidgets(
      'Knowledge Review _busy (_finalize): A -> B -> A while Finalize is out: '
      'Finalize profile is not left disabled for A', (t) async {
    await mountBare(t);
    await openPage(t, 'review');
    await shows(t, 'Goblet Squat');
    final w = holdA(server, 'POST', 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => w.out, what: 'the Finalize is out');
    await awayAndBack(t, w, IntelligenceReviewScreen,
        stopOrigin: 'IntelligenceReview._finalize');
    expect(writesBy(memberA, 'finalize_intelligence'), 1, reason: 'premise');
    await t.tap(find.text('Finalize profile'));
    await settleReal(t, rounds: 12);
    expect(writesBy(memberA, 'finalize_intelligence'), 2,
        reason: 'THE gap: the stop left `_busy` set; Finalize stayed '
            'disabled for good');
    expect(writesBy(memberB, 'finalize_intelligence'), 0);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });
}
