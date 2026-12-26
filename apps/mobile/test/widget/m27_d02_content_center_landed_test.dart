import 'dart:async';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #231 (`_enrichAll`), #236 (`_graphSection`:
// Seed warm-up library), #237 (its `rebuild`), #238 (`_intelSection`:
// AI-enrich full profiles) and #239 (its `rebuild`) of the Content Center.
//
// An admin runs an enrichment batch, a rebuild or a seed; while it is out the
// screen that ran it goes (A -> B -> A, or closed) and a new copy is opened.
// It read the figures BEFORE the write landed and kept them until reopened:
// the screen that ran it reads only for itself. Now that screen says the
// write landed — under the condition on which it reads again itself: a batch
// that answered; a rebuild or a seed whatever it answered — and every other
// open copy reads the figures again, once its role gate has let the member
// in; the newest read wins.
//
// REVIEW_B3 F4: the screen that ran it, when it is gone, no longer throws
// "setState() called after dispose()" from `_refresh()` (each test catches
// what the tap's follow-up throws and asserts it threw nothing), and its
// enrichment loops still start no further batch once it has closed.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are admins. The figures' library read is counted (a GET of exercises).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B3_d02_sites/before/; the REVIEW_B3 F4
// expectations (nothing thrown) from
// cplus-run/mission27/implementations/B3b_review_fixes/before/.

typedef _Site = ({
  String tap,
  String write,
  Object? answer,
  void Function() landed,
  String before,
  String after,
  int refusedReads,
});

bool _figures(Sent s) =>
    s.table == 'exercises' && s.query.contains('video_variants');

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
    expect(thrown, isEmpty, reason: 'nothing else thrown');
  });

  final pages = {'center': () => const ExerciseContentCenterScreen()};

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

  /// REVIEW_B3 F4: the gone copy's follow-up threw nothing (its `_refresh()`
  /// threw "setState() called after dispose()").
  void goneCopyQuiet() {
    expect(thrown, isEmpty, reason: 'the gone copy throws nothing');
  }

  void graphLanded() =>
      server.answers['movement_graph_stats'] = {'nodes': 97, 'edges': 6};
  void intelLanded() => server.answers['intelligence_stats'] = {
        'profiled': 12,
        'total_exercises': 20,
      };

  final sites = <String, _Site>{
    '#231 enrich the library with AI': (
      tap: 'Enrich 1 with AI',
      write: 'enrich-exercise-content',
      answer: {'updated': 1, 'failed': 0, 'remaining_stubs': 0},
      landed: () => server.tables['exercises'] = [
            {
              'id': 'ex-1',
              'muscle_group': 'Legs',
              'equipment': 'None',
              'instructions': ['Stand tall'],
            }
          ],
      before: 'Enrich 1 with AI',
      after: 'Library complete',
      refusedReads: 0,
    ),
    '#236 seed the warm-up library': (
      tap: 'Seed warm-up library',
      write: 'seed_warmup_library',
      answer: {'warmup_edges': 3},
      landed: graphLanded,
      before: '41',
      after: '97',
      refusedReads: 1,
    ),
    '#237 rebuild the movement graph': (
      tap: 'Rebuild',
      write: 'rebuild_movement_graph',
      answer: {'nodes': 97, 'edges': 6},
      landed: graphLanded,
      before: '41',
      after: '97',
      refusedReads: 1,
    ),
    '#238 AI-enrich full profiles': (
      tap: 'AI-enrich full profiles',
      write: 'enrich-exercise-intelligence',
      answer: {'updated': 7, 'failed': 0, 'remaining_drafts': 0},
      landed: intelLanded,
      before: '5 / 20',
      after: '12 / 20',
      refusedReads: 0,
    ),
    '#239 rebuild the intelligence layer': (
      tap: 'Rebuild',
      write: 'rebuild_exercise_intelligence',
      answer: {'profiles': 7},
      landed: intelLanded,
      before: '5 / 20',
      after: '12 / 20',
      refusedReads: 1,
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      Future<void> openCenter(WidgetTester t) async {
        await openPage(t, 'center');
        await shows(t, site.before);
      }

      Future<HeldWrite> start(WidgetTester t) async {
        server.answers[site.write] = site.answer;
        await mountLanded(t, pages);
        await openCenter(t);
        final w = holdA(server, 'POST', site.write);
        final f = find.text(site.tap);
        // The intelligence layer's Rebuild is the second one.
        final button =
            site.write == 'rebuild_exercise_intelligence' ? f.last : f.first;
        await runZonedGuarded<Future<void>>(
            () => t.tap(button), (e, _) => thrown.add(e));
        await pumpUntil(t, () => w.out, what: 'the write is out');
        return w;
      }

      testWidgets(
          'THE defect: A -> B -> A while the write is out, a new copy '
          'opened: it lands and the new copy reads again, once', (t) async {
        final w = await start(t);
        await switchAwayAndBack(t);
        await openCenter(t);
        final before = server.readsBy(memberA, _figures);
        final ofB = server.readsBy(memberB, _figures);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _figures), before + 1);
        expect(find.text(site.after), findsOneWidget,
            reason: 'the new copy shows the figures as they are after it');
        expect(server.readsBy(memberB, _figures), ofB, reason: 'nothing for B');
        expect(t.takeException(), isNull);
        goneCopyQuiet();
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while it is out: read again once',
          (t) async {
        final w = await start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openCenter(t);
        final before = server.readsBy(memberA, _figures);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _figures), before + 1);
        expect(find.text(site.after), findsOneWidget);
        expect(t.takeException(), isNull);
        goneCopyQuiet();
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens the screen: B's copy "
          'reads nothing more, and nothing is read as A', (t) async {
        final w = await start(t);
        await switchTo(t, memberB);
        await openCenter(t);
        expect(landedListenerCount, 1, reason: "premise: B's copy listens");
        final ofA = server.readsBy(memberA, _figures);
        final ofB = server.readsBy(memberB, _figures);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _figures), ofA);
        expect(server.readsBy(memberB, _figures), ofB);
        goneCopyQuiet();
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: read again once, by itself',
          (t) async {
        final w = await start(t);
        final before = server.readsBy(memberA, _figures);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _figures), before + 1,
            reason: 'its own re-read; no second one from the signal');
        expect(find.text(site.after), findsOneWidget);
        await unmountLanded(t);
      });

      testWidgets(
          'control: refused after the screen closed: the new copy reads '
          'again only where the screen that made it would', (t) async {
        server.failing = (s) => s.table == site.write;
        final w = await start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openCenter(t);
        final before = server.readsBy(memberA, _figures);
        await releaseLanded(t, w);
        // A batch that failed is not read again; a rebuild or a seed is,
        // whatever it answered (as the screen that made it does).
        expect(server.readsBy(memberA, _figures), before + site.refusedReads);
        expect(find.text(site.before), findsOneWidget);
        goneCopyQuiet();
        await unmountLanded(t);
      });

      testWidgets(
          'the screen that made it is still mounted under a newer copy: the '
          'newer copy reads again once and shows the figures after it',
          (t) async {
        final w = await start(t);
        await pushAgain(t, 'center');
        expect(landedListenerCount, 2,
            reason: 'premise: both copies are mounted');
        await shows(t, site.before);
        final before = server.readsBy(memberA, _figures);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _figures), before + 2,
            reason: 'the sender reads again itself, and the newer copy once');
        expect(find.text(site.after), findsOneWidget,
            reason: 'the copy on screen shows the figures after it');
        await unmountLanded(t);
      });

      testWidgets(
          "the new copy's own read is still out when the write lands: the "
          'newer read is the one shown', (t) async {
        final w = await start(t);
        await closePage(t);
        final first = holdFirst((s) => _figures(s) && s.who == memberA);
        await openPage(t, 'center');
        await pumpUntil(t, () => first.out, what: "the new copy's read");
        site.landed();
        await releaseLanded(t, w);
        await shows(t, site.after);
        await releaseLanded(t, first);
        expect(find.text(site.after), findsOneWidget,
            reason: 'an older answer does not overwrite the newer one');
        expect(find.text(site.before), findsNothing);
        goneCopyQuiet();
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      "#237 the rebuild lands while the new copy's role gate is still shut: "
      'it reads once, after the gate opens', (t) async {
    server.answers['rebuild_movement_graph'] = {'nodes': 97, 'edges': 6};
    await mountLanded(t, pages);
    await openPage(t, 'center');
    await shows(t, '41');
    final w = holdA(server, 'POST', 'rebuild_movement_graph');
    await runZonedGuarded<Future<void>>(
        () => t.tap(find.text('Rebuild').first), (e, _) => thrown.add(e));
    await pumpUntil(t, () => w.out, what: 'the rebuild is out');
    await switchAwayAndBack(t);
    final profile =
        holdFirst((s) => s.table == 'user_profiles' && s.who == memberA);
    final before = server.readsBy(memberA, _figures);
    await openPage(t, 'center');
    await pumpUntil(t, () => profile.out, what: 'the role read');
    graphLanded();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _figures), before,
        reason: 'nothing is read before the role is confirmed');
    await releaseLanded(t, profile);
    await shows(t, '97');
    expect(server.readsBy(memberA, _figures), before + 1,
        reason: 'the first read, after the gate; no second one');
    goneCopyQuiet();
    await unmountLanded(t);
  });

  // REVIEW_B3 F4: a closed screen's enrichment loop stops after the batch in
  // flight (paid AI); it stopped there before only because `_refresh()`
  // threw.
  for (final (name, write, tap, more, last) in [
    (
      '#231 enrich the library with AI',
      'enrich-exercise-content',
      'Enrich 1 with AI',
      {'updated': 1, 'failed': 0, 'remaining_stubs': 5},
      {'updated': 1, 'failed': 0, 'remaining_stubs': 0},
    ),
    (
      '#238 AI-enrich full profiles',
      'enrich-exercise-intelligence',
      'AI-enrich full profiles',
      {'updated': 7, 'failed': 0, 'remaining_drafts': 5},
      {'updated': 7, 'failed': 0, 'remaining_drafts': 0},
    ),
  ]) {
    group('REVIEW_B3 F4 $name', () {
      /// The first batch, held; it leaves more to do. A further batch would
      /// end the run.
      Future<HeldWrite> firstBatch(WidgetTester t) async {
        server.answers[write] = more;
        await mountLanded(t, pages);
        await openPage(t, 'center');
        await shows(t, tap);
        final w = holdA(server, 'POST', write);
        await runZonedGuarded<Future<void>>(
            () => t.tap(find.text(tap)), (e, _) => thrown.add(e));
        await pumpUntil(t, () => w.out, what: 'the first batch is out');
        server.answers[write] = last;
        return w;
      }

      int batches() => server.to(write).length;

      testWidgets(
          'the screen closes while a batch is out: no further batch starts, '
          'and nothing is thrown', (t) async {
        final w = await firstBatch(t);
        await closePage(t);
        expect(landedListenerCount, 0, reason: 'premise: the screen is gone');
        await releaseLanded(t, w);
        expect(batches(), 1,
            reason: 'the batch in flight only: a closed screen starts none');
        goneCopyQuiet();
        await unmountLanded(t);
      });

      // M32 M27T · REVIEW_B3b F5: closed while the figures are read after a
      // batch that answered and left more to do. Before B3b, `_refresh`
      // returned silently on `!mounted` and the loop sent the next paid batch.
      testWidgets(
          'REVIEW_B3b F5: the screen closes while the post-batch figures read '
          'is out: no further batch starts', (t) async {
        final w = await firstBatch(t);
        final figures = holdFirst((s) => _figures(s) && s.who == memberA);
        await releaseLanded(t, w);
        expect(figures.out, isTrue,
            reason: 'premise: the figures read after the batch is out');
        expect(figures.answered, isFalse, reason: 'premise: and held');
        expect(batches(), 1, reason: 'premise: one batch so far');
        await closePage(t);
        expect(landedListenerCount, 0, reason: 'premise: the screen is gone');
        await releaseLanded(t, figures);
        expect(batches(), 1,
            reason: 'exactly one paid AI call: a screen closed during the '
                'figures read starts no further batch');
        goneCopyQuiet();
        await unmountLanded(t);
      });

      testWidgets('control: the screen stays: the next batch starts',
          (t) async {
        final w = await firstBatch(t);
        await releaseLanded(t, w);
        expect(batches(), 2,
            reason: 'premise: the first answer leaves more to do');
        goneCopyQuiet();
        await unmountLanded(t);
      });
    });
  }

  testWidgets('one listener per open screen, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'center');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
