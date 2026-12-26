import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · LC-3 (LC-2 phase-1 finding 5; LC-2 UX r1 F1 / r2 F1, 3a;
// pre-existing): a reload can draw a SAVED habit stale.
//
// `_read(inPlace: false)` (`reload()`, `_load`) has no in-flight-write guard:
// only an in-place read re-reads when a write was started while it was out
// (`inPlace && writes != _writesStarted`). A reload whose GETs reach the
// server BEFORE a write commits draws that habit as it was before the write,
// and nothing reads `habit_logs` again (no live reload of it), so the list
// keeps the stale row until something reads again. After LC-2 the day's
// points count the confirmed save (the overlay) while the list does not, so
// points and list visibly disagree.
//
// h2 is stored done and h1 not done (target 9 each) in every scenario.
//
//   A.  tick h1 (held); reload() (its client_habits read held) whose
//       habit_logs GETs have ARRIVED and been answered with the old row; the
//       server commits the tick only now; the tick saves while the list
//       loads; then the reload draws. Expected: h1 drawn as it last SAVED
//       (done), not the stale row.
//   A2. as A, with a value-series step (3 of 9, not crossing) instead of a
//       tick. Expected: h1 drawn with value 3.
//   C.  sibling: tick h1 (held); reload() draws completely (old row) while
//       the tick is still out; then the server commits it and the tick
//       saves. Expected: h1 drawn done once it saved.
//
// Premises are asserted with `premise:` reasons; the expected outcome is
// asserted last, on the drawn list only (no fix shape presumed: a re-read, or
// an overlay of confirmed saves, both satisfy it; an optimistic state does
// not occur here, since every write asserted on has SAVED).
//
// C's day COUNT (it sets 10, truth 20: LC-3 phase-1 finding 2) is OUT OF
// SCOPE here and is NOT asserted: it is pending package LC-4. Only C's
// display is.
//
// Phase 2 (shape (a): a read that is not in place re-reads IN PLACE after it
// draws when a save of this list was confirmed after it was asked, a write
// was started since, or one of this list's writes is still out):
//   D.  a value series: step 3 out, step 5 waiting; reload() asked; step 3
//       commits and saves while loading, so step 5 goes out AFTER the read
//       was asked and is still out when the read draws. The read draws its
//       answer first (stale), does not re-read while step 5 is out, then
//       re-reads once after it saves and shows 5.
//   E.  as A: the re-read counts and awards nothing extra (SET 20 once,
//       habit_complete:h1 once, habits_all once) and did happen (one more
//       client_habits GET).
//   F.  a reload with no write in flight does not re-read (GETs counted).
//   G.  as D, but step 5 is REFUSED after the read drew: B7 puts h1 back to
//       what the run last saved (3) over the stale draw (0), then the re-read
//       shows the server row (3).
//
// Fix round 3 (after review r1):
//   H.  (QA r1 5) as A, but the re-read itself fails: the list stays drawn
//       (no error state), `LiveHabitNotifier.reread` is reported once,
//       nothing extra is counted or awarded, and a later reload that
//       succeeds shows the server row.
//   I1. (QA r1 6) as D, but member B signs in while the re-read waits for
//       step 5; step 5 then answers: nothing is read or drawn for A, and
//       nothing is counted or awarded.
//   I2. (QA r1 6) as A, but B signs in while the re-read's answer is out;
//       it then answers: nothing of A's is drawn, counted or awarded.
//   J1. (QA r1 7) two reloads asked before a tick commits; the tick saves;
//       the newer reload answers first: it draws and re-reads once; the
//       older one's answer, last, is dropped (not drawn, no re-read).
//   J2. as J1, the older reload answering first (its re-read held): each
//       reload re-reads at most once; the held older re-read, answering
//       last, is not drawn; the final list is the server row.
//   K.  (security r1 F3) the route to `writes != _writesStarted`: an
//       in-place read asked before reload() answers first and draws while
//       the reload is out; the member starts a tick on that list, which is
//       REFUSED before the reload draws. The reload then re-reads once, for
//       that reason alone (nothing saved, nothing out).
//
// RESIDUALS (lead decisions, M32 LC-3 r1; no behaviour change):
//   - Security r1 F1 -> C.5 #3: during the one round trip of the re-read,
//     a relative step (`incrementValue`) builds on the stale drawn value,
//     and the re-read is then dropped (a write started since it was asked).
//     Not reachable from the UI today (the card uses the absolute-value
//     slider). Closing it needs an overlay of unsaved state: C.5 #3.
//   - Security r1 F2 -> C.5 #2: the stale view lasts for as long as one of
//     the list's writes is out (D: drawn 0 over an optimistic 5); it has no
//     timeout. C.5 #2.
//
// MOCKED: support/coach_tools_server.dart (real auth; a held answer is the
// one true when the request ARRIVED). The fake stores no write: the test puts
// the committed row in `tables` itself, after the reload's GETs arrived.

class _App extends StatelessWidget {
  const _App();

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: Consumer(builder: (context, ref, _) {
            ref.watch(liveHabitNotifierProvider);
            return const Text('habits');
          }),
        ),
      );
}

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];
  // The member's queue of writes is kept across lists and generations: each
  // test has its own habit ids.
  var tests = 0;
  var h1 = 'h1';
  var h2 = 'h2';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> habit(String id, String client) => {
        'id': id,
        'client_id': client,
        'name': 'Walk $id',
        'target_value': 9,
        'unit': 'times',
        'is_active': true,
      };

  String today() => DateTime.now().toIso8601String().split('T')[0];

  Map<String, Object?> log(String id, {int value = 9}) => {
        'habit_id': id,
        'user_id': memberA,
        'logged_date': today(),
        'value': value,
        'completed': value >= 9,
      };

  setUp(() {
    h1 = 'h1-m32lc3-${++tests}';
    h2 = 'h2-m32lc3-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
    // h2 stored done; h1 not.
    server.tables['habit_logs'] = [log(h2)];
  });
  tearDown(resetFailureSink);

  bool writeOfH1(Sent s) =>
      s.table == 'habit_logs' &&
      s.method == 'POST' &&
      s.who == memberA &&
      s.json['habit_id'] == h1;
  bool habitsReadA(Sent s) =>
      s.table == 'client_habits' && s.method == 'GET' && s.who == memberA;
  bool logsReadA(Sent s) =>
      s.table == 'habit_logs' && s.method == 'GET' && s.who == memberA;
  bool scoreWriteA(Sent s) =>
      s.table == 'daily_scores' && s.isWrite && s.who == memberA;

  List<Sent> sentOf(bool Function(Sent) kind) =>
      server.log.where(kind).toList();

  /// The day's habits_points A's writes set, in the order sent.
  List<Object?> pointsSet() => [
        for (final s in server.log)
          if (scoreWriteA(s))
            switch (jsonDecode(s.body)) {
              final List<Object?> l => (l.first as Map)['habits_points'],
              final Map<String, Object?> m => m['habits_points'],
              _ => null,
            },
      ];

  /// The score actions A asked for (`award_points`), in order.
  List<String> awards() => [
        for (final s in server.log)
          if (s.table == 'award_points' && s.who == memberA)
            [
              s.json['p_action'],
              if (s.json['p_ref_id'] != null) s.json['p_ref_id'],
            ].join(':'),
      ];

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  /// The next request of [kind] (counted from now) is held.
  Completer<void> holdNext(bool Function(Sent) kind) {
    final n = sentOf(kind).length + 1;
    return hold((s) => kind(s) && sentOf(kind).length == n);
  }

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const AccountScope(child: _App()));
    await settleReal(t, rounds: 10);
  }

  ProviderContainer live(WidgetTester t) => ProviderScope.containerOf(
      t.element(find.text('habits', skipOffstage: false)));
  LiveHabitNotifier notifier(WidgetTester t) =>
      live(t).read(liveHabitNotifierProvider.notifier);
  AsyncValue<List<Habit>> listOf(WidgetTester t) =>
      live(t).read(liveHabitNotifierProvider);
  Habit drawnOf(WidgetTester t, String id) =>
      listOf(t).requireValue.firstWhere((h) => h.id == id);

  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  void expectMounted(WidgetTester t) {
    expect(drawnOf(t, h1).isCompletedToday, isFalse,
        reason: 'premise: h1 drawn not done');
    expect(drawnOf(t, h1).currentValue, 0, reason: 'premise: h1 drawn at 0');
    expect(drawnOf(t, h2).isCompletedToday, isTrue,
        reason: 'premise: h2 drawn done');
    expect(pointsSet(), isEmpty, reason: 'premise: nothing counted at mount');
  }

  void expectNoHabitFailure() => expect(
      reported.where((f) => f.origin.startsWith('LiveHabitNotifier')),
      isEmpty,
      reason: 'premise: no habit write, read or count failed');

  /// h1's write ([start]) is out, held; reload() is called with its
  /// client_habits read held, and its habit_logs GETs arrive and are answered
  /// while the row is still OLD; only then the server commits the write
  /// ([committed]); the write saves while the list loads; the reload draws.
  /// Checks every premise. [beforeDraw] (H, I2) runs just before the reload
  /// is let draw: the reload's own GETs have all been answered by then.
  Future<void> saveAfterReloadAsked(WidgetTester t,
      {required Future<bool> Function() start,
      required Map<String, Object?> sentJson,
      required Map<String, Object?> committed,
      void Function()? beforeDraw}) async {
    final writeHeld = holdNext(writeOfH1);
    await mount(t);
    expectMounted(t);

    // 1. h1's write is out, held.
    final answer = said(start());
    await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
        what: "h1's write is out");
    for (final e in sentJson.entries) {
      expect(sentOf(writeOfH1).single.json[e.key], e.value,
          reason: 'premise: the write sends ${e.key} ${e.value}');
    }

    // 2. reload(): its client_habits read is held (the list loads); its
    //    habit_logs GETs arrive while the row is still the old one.
    final logsBefore = sentOf(logsReadA).length;
    final readHeld = holdNext(habitsReadA);
    final reads = sentOf(habitsReadA).length;
    unawaited(notifier(t).reload());
    await pumpUntil(
        t,
        () =>
            sentOf(habitsReadA).length == reads + 1 &&
            sentOf(logsReadA).length >= logsBefore + 2,
        what: "the reload's GETs have arrived");
    expect(listOf(t).isLoading, isTrue, reason: 'premise: the list is loading');
    expect(answer(), isNull,
        reason: "premise: the write has not answered when the reload's GETs "
            'arrive');
    expect(
        server.tables['habit_logs']!.any((r) => r['habit_id'] == h1), isFalse,
        reason: "premise: h1's row is still the old one (none) when the "
            "reload's GETs arrive");

    // 3. The server commits the write only now; it saves while loading.
    server.tables['habit_logs'] = [committed, log(h2)];
    writeHeld.complete();
    await pumpUntil(t, () => answer() != null, what: 'the write answers');
    await settleReal(t, rounds: 14);
    expect(answer(), isTrue, reason: 'premise: the write SAVED');
    expect(listOf(t).isLoading, isTrue,
        reason: 'premise: it saved while the reload was loading');
    expect(sentOf(writeOfH1).length, 1,
        reason: 'premise: one write of h1, nothing else');

    // 4. The reload draws.
    beforeDraw?.call();
    readHeld.complete();
    await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
    await settleReal(t, rounds: 14);
    expect(drawnOf(t, h2).isCompletedToday, isTrue,
        reason: 'premise: h2 drawn done');
    expectNoHabitFailure();
  }

  group('M32 · LC-3: a reload asked before a save commits draws it stale', () {
    testWidgets(
        'A: a tick of h1 saves while a reload whose GETs arrived before the '
        'commit loads: the list shows h1 as it last SAVED (done)', (t) async {
      await saveAfterReloadAsked(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1));
      // LC-2's overlay counts the confirmed save: this is what the list must
      // agree with.
      expect(pointsSet(), [20],
          reason: 'premise (LC-2 overlay): the points count h1 done, 2 of 2');

      final h = drawnOf(t, h1);
      expect(
          (done: h.isCompletedToday, value: h.currentValue),
          (done: true, value: 9),
          reason: 'expected: once the tick has SAVED and the reload has drawn, '
              'h1 is shown as it last saved (done, 9), not the row the read '
              'saw before the commit; points ${pointsSet()} already count it '
              'done');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'A2: a value step 3 (of 9, not crossing) of h1 saves while a reload '
        'whose GETs arrived before the commit loads: the list shows 3',
        (t) async {
      await saveAfterReloadAsked(t,
          start: () => notifier(t).updateValue(h1, 3),
          sentJson: {'completed': false, 'value': 3},
          committed: log(h1, value: 3));
      expect(pointsSet(), isEmpty,
          reason: 'premise: a step that does not cross the target counts '
              'nothing');

      final h = drawnOf(t, h1);
      expect(
          (done: h.isCompletedToday, value: h.currentValue),
          (done: false, value: 3),
          reason: 'expected: once the step has SAVED and the reload has '
              'drawn, h1 is shown as it last saved (3 of 9), not the row the '
              'read saw before the commit (0)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'C (sibling): a reload draws completely while a tick of h1 is still '
        'out; the tick then saves: the list shows h1 done', (t) async {
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'the tick is out');
      expect(sentOf(writeOfH1).single.json['completed'], isTrue,
          reason: 'premise: the tick makes h1 done');

      // reload() draws completely while the tick is out (old row).
      await notifier(t).reload();
      await settleReal(t, rounds: 14);
      expect(listOf(t).hasValue, isTrue, reason: 'premise: the reload drew');
      expect(tick(), isNull, reason: 'premise: the tick is still out');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: drawn as the server had it (not done)');

      // The server commits the tick; it saves.
      server.tables['habit_logs'] = [log(h1), log(h2)];
      writeHeld.complete();
      await pumpUntil(t, () => tick() != null, what: 'the tick answers');
      await settleReal(t, rounds: 14);
      expect(tick(), isTrue, reason: 'premise: the tick SAVED');
      expectNoHabitFailure();

      final h = drawnOf(t, h1);
      expect(
          (done: h.isCompletedToday, value: h.currentValue),
          (done: true, value: 9),
          reason: 'expected: once the tick has SAVED (after the reload drew), '
              'h1 is shown as it last saved (done, 9), not the pre-commit '
              'row; observed points ${pointsSet()} (truth: 20)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  group('M32 · LC-3 phase 2: the re-read after a reload draws', () {
    /// h1's value step 3 is out (held) and step 5 waits behind it; reload()
    /// is asked (its client_habits read held) and its habit_logs GETs are
    /// answered with the OLD row; step 3 commits and saves while loading, so
    /// step 5 goes out AFTER the read was asked, held; the reload draws.
    /// [refuse5]: the server refuses step 5. Returns step 5's answer, the
    /// completer that releases it, and the client_habits GETs sent before
    /// the reload.
    Future<({bool? Function() step5, Completer<void> release5, int reads})>
        step5OutWhenReloadDraws(WidgetTester t, {bool refuse5 = false}) async {
      final step3Held = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      final step3 = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'step 3 is out');
      final step5 = said(notifier(t).updateValue(h1, 5));
      await settleReal(t, rounds: 4);
      expect(sentOf(writeOfH1).length, 1,
          reason: 'premise: step 5 waits behind step 3 (not sent yet)');
      final step5Held = holdNext(writeOfH1);
      if (refuse5) {
        server.failing = (s) => writeOfH1(s) && s.json['value'] == 5;
      }

      final logsBefore = sentOf(logsReadA).length;
      final readHeld = holdNext(habitsReadA);
      final reads = sentOf(habitsReadA).length;
      unawaited(notifier(t).reload());
      await pumpUntil(
          t,
          () =>
              sentOf(habitsReadA).length == reads + 1 &&
              sentOf(logsReadA).length >= logsBefore + 2,
          what: "the reload's GETs have arrived");
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: the list is loading');
      expect(
          server.tables['habit_logs']!.any((r) => r['habit_id'] == h1),
          isFalse,
          reason: "premise: h1's row is still the old one (none) when the "
              "reload's GETs arrive");

      // Step 3 commits and saves while loading; step 5 goes out (after the
      // read was asked) and is held.
      server.tables['habit_logs'] = [log(h1, value: 3), log(h2)];
      step3Held.complete();
      await pumpUntil(t, () => step3() != null && sentOf(writeOfH1).length == 2,
          what: 'step 3 answers and step 5 goes out');
      await settleReal(t, rounds: 8);
      expect(step3(), isTrue, reason: 'premise: step 3 SAVED');
      expect(sentOf(writeOfH1).last.json['value'], 5,
          reason: 'premise: the second write sends 5');
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: step 5 went out while the reload was loading');
      expect(step5(), isNull, reason: 'premise: step 5 is out');

      // The reload draws its answer (h1 as the read saw it: none, 0).
      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(step5(), isNull,
          reason: 'premise: step 5 is still out when the reload draws');
      expect(drawnOf(t, h1).currentValue, 0,
          reason: 'draw first: the reload drew the answer it was given (it '
              'is not thrown away while a write is out)');
      expect(sentOf(habitsReadA).length, reads + 1,
          reason: 'no re-read while one of the list\'s writes is out');
      return (step5: step5, release5: step5Held, reads: reads);
    }

    testWidgets(
        'D: a write that goes out during the reload (after it was asked) and '
        'is still out when it draws: the list re-reads once after the write '
        'saves and shows the saved state (5)', (t) async {
      final s = await step5OutWhenReloadDraws(t);

      server.tables['habit_logs'] = [log(h1, value: 5), log(h2)];
      s.release5.complete();
      await pumpUntil(t, () => s.step5() != null, what: 'step 5 answers');
      await settleReal(t, rounds: 14);
      expect(s.step5(), isTrue, reason: 'premise: step 5 SAVED');
      expectNoHabitFailure();

      expect(sentOf(habitsReadA).length, s.reads + 2,
          reason: 'expected: one re-read, after step 5 answered');
      final h = drawnOf(t, h1);
      expect((done: h.isCompletedToday, value: h.currentValue),
          (done: false, value: 5),
          reason: 'expected: after the re-read, h1 is shown as it last saved '
              '(5 of 9)');
      expect(pointsSet(), isEmpty,
          reason: 'no step crossed the target: nothing counted');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'E: the re-read after A pays and counts nothing extra (SET 20 once, '
        'habit_complete once, habits_all once)', (t) async {
      final reads = sentOf(habitsReadA).length;
      await saveAfterReloadAsked(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1));
      await settleReal(t, rounds: 14);

      // mount (1) + reload (1) + the re-read (1).
      expect(sentOf(habitsReadA).length, reads + 3,
          reason: 'premise: the reload re-read once after it drew');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: the re-read shows h1 done');

      expect(pointsSet(), [20],
          reason: 'expected: the day SET once (LC-2 payment at the first '
              'draw), not again by the re-read');
      expect(awards(), ['habit_complete:$h1', 'habits_all'],
          reason: 'expected: habit_complete once (the save) and habits_all '
              'once (the payment); nothing from the re-read');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('F: a reload with no write in flight does not re-read',
        (t) async {
      await mount(t);
      expectMounted(t);
      final reads = sentOf(habitsReadA).length;
      final logs = sentOf(logsReadA).length;

      await notifier(t).reload();
      await settleReal(t, rounds: 14);

      expect(listOf(t).hasValue, isTrue, reason: 'premise: the reload drew');
      expect(sentOf(habitsReadA).length, reads + 1,
          reason: 'expected: one client_habits GET (the reload), no re-read');
      expect(sentOf(logsReadA).length, logs + 2,
          reason: 'expected: two habit_logs GETs (the reload), no re-read');
      expect(pointsSet(), isEmpty);
      expectNoHabitFailure();

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'G: a write refused during the reload (after it drew): B7 puts h1 '
        'back to what last saved (3), then the re-read shows the server row',
        (t) async {
      final s = await step5OutWhenReloadDraws(t, refuse5: true);

      // The re-read's client_habits GET is held, to see B7 before it draws.
      final rereadHeld = holdNext(habitsReadA);
      s.release5.complete();
      await pumpUntil(t, () => s.step5() != null, what: 'step 5 answers');
      await pumpUntil(t, () => sentOf(habitsReadA).length == s.reads + 2,
          what: 'the re-read is asked');
      expect(s.step5(), isFalse, reason: 'premise: step 5 was REFUSED');
      expect(notifier(t).failureOf(h1), isNotNull,
          reason: "premise: h1's failure is recorded");
      expect(
          reported.map((f) => f.origin).where(
              (o) => o.startsWith('LiveHabitNotifier')),
          ['LiveHabitNotifier.updateValue'],
          reason: 'premise: only the refused step failed');
      final restored = drawnOf(t, h1);
      expect((done: restored.isCompletedToday, value: restored.currentValue),
          (done: false, value: 3),
          reason: 'expected (B7): h1 put back to what the run last saved (3), '
              'over the stale draw (0), before the re-read draws');

      rereadHeld.complete();
      await settleReal(t, rounds: 14);
      expect(sentOf(habitsReadA).length, s.reads + 2,
          reason: 'expected: exactly one re-read');
      final h = drawnOf(t, h1);
      expect((done: h.isCompletedToday, value: h.currentValue),
          (done: false, value: 3),
          reason: 'expected: the re-read shows the server row (3 of 9)');
      expect(pointsSet(), isEmpty, reason: 'nothing crossed: nothing counted');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    // ── Fix round 3 (review r1) ───────────────────────────────────────────

    /// Score writes and award requests by anyone, sent from log index [from].
    List<Sent> countsSince(int from) => [
          for (final s in server.log.skip(from))
            if ((s.table == 'daily_scores' && s.isWrite) ||
                s.table == 'award_points')
              s,
        ];

    /// A's habit reads (client_habits or habit_logs) sent from index [from].
    List<Sent> readsOfASince(int from) => [
          for (final s in server.log.skip(from))
            if (habitsReadA(s) || logsReadA(s)) s,
        ];

    void expectNoHabitOfA(WidgetTester t) {
      final now = listOf(t);
      if (!now.hasValue) return; // B's list loading: nothing of A's drawn
      expect(now.requireValue.map((h) => h.id), isNot(anyOf(contains(h1),
          contains(h2))),
          reason: "expected: none of A's habits drawn for B");
    }

    testWidgets(
        "H: the reload's re-read itself fails: the list stays drawn, the "
        'failure is reported once, nothing extra is counted, and a later '
        'reload shows the server row', (t) async {
      final reads = sentOf(habitsReadA).length;
      late Completer<void> rereadHeld;
      await saveAfterReloadAsked(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1),
          beforeDraw: () {
            // The reload's own GETs were all answered: only the re-read's
            // client_habits GET fails (held, to fail it after the draw).
            rereadHeld = holdNext(habitsReadA);
            server.failing = habitsReadA;
          });
      expect(sentOf(habitsReadA).length, reads + 3,
          reason: 'premise: mount, reload and the re-read were asked');
      expect(listOf(t).hasValue, isTrue, reason: 'premise: the reload drew');
      expect(pointsSet(), [20], reason: 'premise (LC-2): the day SET once');

      rereadHeld.complete();
      await settleReal(t, rounds: 14);
      server.failing = (_) => false;

      expect((error: listOf(t).hasError, drawn: listOf(t).hasValue),
          (error: false, drawn: true),
          reason: 'expected: a failed re-read keeps the list drawn (no error '
              'state)');
      expect(
          reported
              .map((f) => f.origin)
              .where((o) => o.startsWith('LiveHabitNotifier')),
          ['LiveHabitNotifier.reread'],
          reason: 'expected: the failed re-read reported exactly once');
      expect(sentOf(habitsReadA).length, reads + 3,
          reason: 'expected: the failed re-read is not retried by itself');
      expect(pointsSet(), [20], reason: 'expected: nothing counted again');
      expect(awards(), ['habit_complete:$h1', 'habits_all'],
          reason: 'expected: nothing awarded again');

      // A later reload that succeeds shows the server row.
      await notifier(t).reload();
      await settleReal(t, rounds: 14);
      final h = drawnOf(t, h1);
      expect((done: h.isCompletedToday, value: h.currentValue),
          (done: true, value: 9),
          reason: 'expected: a later successful reload shows the server row');
      expect(sentOf(habitsReadA).length, reads + 4,
          reason: 'expected: that reload asked after the save: no re-read');
      expect(pointsSet(), [20], reason: 'expected: nothing counted again');
      expect(awards(), ['habit_complete:$h1', 'habits_all'],
          reason: 'expected: nothing awarded again');
      expect(
          reported.where((f) => f.origin == 'LiveHabitNotifier.reread').length,
          1,
          reason: 'expected: still the one report');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'I1: B signs in while the re-read waits for step 5; step 5 then '
        "answers: nothing is read, drawn, counted or awarded for A",
        (t) async {
      final s = await step5OutWhenReloadDraws(t);
      final from = server.log.length;

      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      final afterSwitch = server.log.length;
      expect(readsOfASince(from), isEmpty,
          reason: 'premise: the re-read was still waiting (step 5 out)');

      server.tables['habit_logs'] = [log(h1, value: 5), log(h2)];
      s.release5.complete();
      await pumpUntil(t, () => s.step5() != null, what: 'step 5 answers');
      await settleReal(t, rounds: 14);

      // M32 LC-3 security r2 note 1: as ANY member, not only as A — a
      // re-read of A's list sent with B's token would not show up as A's.
      // (B's own list finished loading before [afterSwitch].)
      expect(
          [
            for (final s in server.log.skip(afterSwitch))
              if (s.method == 'GET' &&
                  (s.table == 'client_habits' || s.table == 'habit_logs'))
                s,
          ],
          isEmpty,
          reason: 'expected: no re-read asked, as any member (A or B), once '
              'B is signed in');
      expectNoHabitOfA(t);
      expect(countsSince(from), isEmpty,
          reason: 'expected: nothing counted or awarded after the switch');
      expect(pointsSet(), isEmpty, reason: 'expected: nothing counted for A');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "I2: B signs in while the re-read's answer is out; it then answers: "
        "nothing of A's is drawn, counted or awarded", (t) async {
      final reads = sentOf(habitsReadA).length;
      late Completer<void> rereadHeld;
      await saveAfterReloadAsked(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1),
          beforeDraw: () => rereadHeld = holdNext(habitsReadA));
      expect(sentOf(habitsReadA).length, reads + 3,
          reason: 'premise: the re-read was asked (held)');
      final awardsBefore = awards();
      final pointsBefore = pointsSet();

      final from = server.log.length;
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      rereadHeld.complete();
      await settleReal(t, rounds: 14);

      expectNoHabitOfA(t);
      expect(countsSince(from), isEmpty,
          reason: 'expected: nothing counted or awarded after the switch');
      expect(pointsSet(), pointsBefore,
          reason: "expected: A's count unchanged by the re-read");
      expect(awards(), awardsBefore,
          reason: "expected: A's awards unchanged by the re-read");
      expect(
          reported.where((f) => f.origin == 'LiveHabitNotifier.reread'),
          isEmpty,
          reason: 'expected: the dropped answer is not a failure');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    /// A tick of h1 is out (held); two reloads are asked, each with its
    /// client_habits read held and its habit_logs GETs answered OLD; the
    /// tick then commits and saves while both load. Returns the two holds
    /// (older, newer) and the client_habits GETs sent before the reloads.
    Future<({Completer<void> r1, Completer<void> r2, int reads})>
        twoReloadsThenSave(WidgetTester t) async {
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'the tick is out');

      final logsBefore = sentOf(logsReadA).length;
      final reads = sentOf(habitsReadA).length;
      final r1 = holdNext(habitsReadA);
      unawaited(notifier(t).reload());
      await pumpUntil(
          t,
          () =>
              sentOf(habitsReadA).length == reads + 1 &&
              sentOf(logsReadA).length >= logsBefore + 2,
          what: "reload 1's GETs have arrived");
      final r2 = holdNext(habitsReadA);
      unawaited(notifier(t).reload());
      await pumpUntil(
          t,
          () =>
              sentOf(habitsReadA).length == reads + 2 &&
              sentOf(logsReadA).length >= logsBefore + 4,
          what: "reload 2's GETs have arrived");
      expect(
          server.tables['habit_logs']!.any((r) => r['habit_id'] == h1),
          isFalse,
          reason: "premise: h1's row is still the old one (none) when both "
              "reloads' GETs arrive");

      server.tables['habit_logs'] = [log(h1), log(h2)];
      writeHeld.complete();
      await pumpUntil(t, () => tick() != null, what: 'the tick answers');
      await settleReal(t, rounds: 14);
      expect(tick(), isTrue, reason: 'premise: the tick SAVED');
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: it saved while both reloads were loading');
      return (r1: r1, r2: r2, reads: reads);
    }

    /// h1's done state at each value drawn from now on.
    List<bool> drawsOf(WidgetTester t) {
      final draws = <bool>[];
      final sub = live(t).listen<AsyncValue<List<Habit>>>(
          liveHabitNotifierProvider, (_, next) {
        if (next.hasValue && !next.isLoading) {
          draws.add(next.requireValue
              .firstWhere((h) => h.id == h1)
              .isCompletedToday);
        }
      });
      addTearDown(sub.close);
      return draws;
    }

    testWidgets(
        'J1: two reloads while a tick is confirmed, the newer answering '
        'first: only it draws and re-reads (once); the older answer is '
        'dropped; the list ends on the server row', (t) async {
      final s = await twoReloadsThenSave(t);
      final draws = drawsOf(t);

      s.r2.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'reload 2 draws');
      await settleReal(t, rounds: 14);
      expect(sentOf(habitsReadA).length, s.reads + 3,
          reason: 'expected: reload 2 re-read once');
      expect(draws, [false, true],
          reason: "expected: reload 2's answer (stale), then its re-read "
              '(the server row)');

      s.r1.complete();
      await settleReal(t, rounds: 14);
      expect(draws, [false, true],
          reason: "expected: reload 1's older answer is not drawn");
      expect(sentOf(habitsReadA).length, s.reads + 3,
          reason: 'expected: and does not re-read');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'expected: the list ends on the server row (done)');
      expect(pointsSet(), [20], reason: 'expected: the day SET once');
      expect(awards(), ['habit_complete:$h1', 'habits_all'],
          reason: 'expected: awarded once');
      expectNoHabitFailure();

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'J2: two reloads while a tick is confirmed, the older answering '
        'first: each re-reads at most once, the older re-read answering last '
        'is not drawn, and the list ends on the server row', (t) async {
      final s = await twoReloadsThenSave(t);
      final draws = drawsOf(t);

      // Reload 1 draws; its re-read is held.
      final reread1 = holdNext(habitsReadA);
      s.r1.complete();
      await pumpUntil(t, () => sentOf(habitsReadA).length == s.reads + 3,
          what: "reload 1's re-read is asked");
      expect(draws, [false], reason: 'premise: reload 1 drew (stale)');

      // Reload 2 draws and re-reads.
      s.r2.complete();
      await settleReal(t, rounds: 14);
      expect(sentOf(habitsReadA).length, s.reads + 4,
          reason: 'expected: one re-read per reload, no more');
      expect(draws.last, isTrue,
          reason: "expected: reload 2's re-read drew the server row");
      final drawn = draws.length;

      reread1.complete();
      await settleReal(t, rounds: 14);
      expect(draws.length, drawn,
          reason: "expected: reload 1's re-read, older, is not drawn");
      expect(sentOf(habitsReadA).length, s.reads + 4,
          reason: 'expected: no further re-read');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'expected: the list ends on the server row (done)');
      expect(pointsSet(), [20], reason: 'expected: the day SET once');
      expect(awards(), ['habit_complete:$h1', 'habits_all'],
          reason: 'expected: awarded once');
      expectNoHabitFailure();

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'K (security r1 F3): an in-place read asked before reload() draws '
        'first; a tick on that list is refused before the reload draws: the '
        'reload re-reads once (`writes != _writesStarted` alone)', (t) async {
      await mount(t);
      expectMounted(t);
      final reads = sentOf(habitsReadA).length;

      // 1. An in-place read is asked (held), then reload() (held).
      final inPlaceHeld = holdNext(habitsReadA);
      unawaited(notifier(t).rereadInPlace());
      await pumpUntil(t, () => sentOf(habitsReadA).length == reads + 1,
          what: 'the in-place read is asked');
      final reloadHeld = holdNext(habitsReadA);
      unawaited(notifier(t).reload());
      await pumpUntil(t, () => sentOf(habitsReadA).length == reads + 2,
          what: 'the reload is asked');
      expect(listOf(t).isLoading, isTrue, reason: 'premise: the list loads');

      // 2. The older, in-place read answers first and draws.
      inPlaceHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue,
          what: 'the in-place read draws');
      await settleReal(t, rounds: 6);
      expect(sentOf(habitsReadA).length, reads + 2,
          reason: 'premise: the in-place read drew without reading again');

      // 3. The member ticks h1 on that list; the server refuses it, and the
      //    refusal is answered before the reload draws.
      server.failing = writeOfH1;
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => tick() != null, what: 'the tick answers');
      await settleReal(t, rounds: 6);
      server.failing = (_) => false;
      expect(tick(), isFalse, reason: 'premise: the tick was REFUSED');
      expect(sentOf(writeOfH1).length, 1, reason: 'premise: one write');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: B7 put h1 back');
      expect(sentOf(habitsReadA).length, reads + 2,
          reason: 'premise: nothing read again yet (the reload still out)');
      expect(
          reported.map((f) => f.origin).where(
              (o) => o.startsWith('LiveHabitNotifier')),
          ['LiveHabitNotifier.toggleComplete'],
          reason: 'premise: only the refused tick failed');

      // 4. The reload draws: a write was started since it was asked, none
      //    saved since, none out.
      reloadHeld.complete();
      await settleReal(t, rounds: 14);
      expect(sentOf(habitsReadA).length, reads + 3,
          reason: 'expected: the reload re-reads once, for the write started '
              'since it was asked');
      final h = drawnOf(t, h1);
      expect((done: h.isCompletedToday, value: h.currentValue),
          (done: false, value: 0),
          reason: 'expected: the server row (the refused tick not stored)');
      expect(pointsSet(), isEmpty, reason: 'nothing saved: nothing counted');
      expect(awards(), isEmpty, reason: 'nothing saved: nothing awarded');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}
