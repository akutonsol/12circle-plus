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

// Mission 32 · LC-4 (LC-3 phase-1 finding 2, scenario C; pre-existing): the
// day's count is taken from a drawn row that predates the save being counted.
//
// A reload that is not in place (`reload()`) draws completely while a write
// of h1 is still out: the list then shows h1 as the server had it BEFORE the
// write (its optimistic state is replaced). When the write saves,
// `_scoreSaved` counts `state.valueOrNull` — the list that still holds h1's
// PRE-write row — so `addHabitPoints` SETS the day from a state the server no
// longer has, and `habits_all` is judged from it too. LC-3's re-read draws
// the row afterwards but counts nothing, so the wrong SET stays.
//
// Scenarios (target 9 for every habit; points = round(done / total * 20)):
//   C-tick.  h2 stored done, h1 not. Tick h1 (held); reload() draws fully
//            (h1 old row); the tick commits and saves. Expected: SET [20]
//            and habits_all (both done, no write out).
//   C-value. As C-tick, with a value step 9 of 9 (crossing) instead of a tick.
//   C-two.   Neither stored done. Tick h1 and h2 (both held); reload() draws
//            fully; h2 commits and saves; then h1 commits and saves.
//            Expected: SET [10, 20] and habits_all once. By h1's save h2's
//            write is over, so `_memberSaved` has FORGOTTEN h2's save
//            (`_forgetSaved`): a fix that looked only there would count h2
//            from the stale draw (this discriminates fix shapes).
//   R.       (`_markOthers` / `_recount` built on the stale draw) h2 stored
//            done, h1 not. Untick h2 (held; the server will REFUSE it) and
//            tick h1 (held); reload() draws fully; h1 commits and saves (its
//            count marks h2's write); h2 is refused: B7 puts h2 back (done)
//            and h2's recount runs after h1's count, from the list as drawn.
//            Expected: SET [20, 20] (h1 saved done; h2 never left done on the
//            server). habits_all: NOT given — guard, as the existing rule
//            gives it without the reload (the count then sees h2's
//            optimistic untick) and as LC-2 S-1(a) withholds it while a
//            counted habit has a write out; a recount never awards.
//   V-basis. (the value path's crossing basis) As C-tick, with LC-3's
//            re-read held so the stale row is still drawn; the member then
//            sets h1 to 5 (below target) and it saves. h1 went done -> not
//            done on the server, so the day must be counted again: expected
//            SET [20, 10]. `_lastSaved` takes the stale DRAWN row as the
//            run's basis ("not done"), so the step "does not cross" and is
//            not counted.
//
// Phase 2 (the fix: this list's confirmed saves newer than the read drawn
// are counted over the rows that read drew; LC-4 habits_all guard):
//   f1.      a row changed here since the draw (an optimistic newer write) is
//            counted as shown, never replaced by an earlier confirmed save.
//   f2.      B7 restore (double tap, the untick refused): the row is shown as
//            B7 puts it back and counted as shown; no habits_all while a
//            newer write of the saving habit follows over its read row.
//   g.       a save confirmed before the drawn read was asked is not
//            overlaid (the read holds it; here it was changed elsewhere).
//   h.       account switch: nothing of A's counted after B signs in; B's
//            count from B's rows only.
//   i.       CONTROL for owner item O-LC2-2 (finding 6, out of scope): pins
//            today's habits_all while another habit is shown optimistic.
//
// Fix round 2 (review r1: security F-1/F-2, QA findings 1 and 4):
//   j.       (L11) a value run seeded from the stale read row: after its first
//            step saves, the next step is judged from [_ValueWrites.last],
//            not the count basis (`series.countBasis = null`).
//   k.       (`seededFromDrawn`) a value run started while this list's own
//            write of the habit is out takes no count basis: it is judged
//            from the run's shared last save, not this list's overlay.
//   l.       (L8) two confirmed saves of one habit after a draw: the NEWER is
//            the overlay (`had.by < by`).
//   In j and k the middle count counts the list as drawn, where the habit
//   already shows the newer step's optimistic value (existing B9 rule,
//   guarded by its mark; as in f1). That is not what j/k test: each pins
//   that the LAST step counts at all.
//
// Premises are asserted with `premise:` reasons; the expected outcome last.
// No fix shape is presumed. Every write whose state is expected in a count
// has SAVED (the server answered it) and been committed in the fake's tables:
// no optimistic state is expected in any count.
//
// MOCKED: support/coach_tools_server.dart (real auth; a held answer is the
// one true when the request ARRIVED). The fake stores no write: the test puts
// the committed row in `tables` itself.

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
    h1 = 'h1-m32lc4-${++tests}';
    h2 = 'h2-m32lc4-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
    // h2 stored done; h1 not (C-two overrides this before mounting).
    server.tables['habit_logs'] = [log(h2)];
  });
  tearDown(resetFailureSink);

  bool writeOf(Sent s, String id) =>
      s.table == 'habit_logs' &&
      s.method == 'POST' &&
      s.who == memberA &&
      s.json['habit_id'] == id;
  bool writeOfH1(Sent s) => writeOf(s, h1);
  bool writeOfH2(Sent s) => writeOf(s, h2);
  bool habitsReadA(Sent s) =>
      s.table == 'client_habits' && s.method == 'GET' && s.who == memberA;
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
  ({bool done, int value}) rowOf(WidgetTester t, String id) {
    final h = drawnOf(t, id);
    return (done: h.isCompletedToday, value: h.currentValue);
  }

  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  void expectNoHabitFailure() => expect(
      reported.where((f) => f.origin.startsWith('LiveHabitNotifier')),
      isEmpty,
      reason: 'premise: no habit write, read or count failed');

  /// reload() draws COMPLETELY while each write in [out] is still out: the
  /// list shows the server's rows as they were before those writes.
  Future<void> reloadDrawsWhileOut(
      WidgetTester t, List<bool? Function()> out) async {
    final reads = sentOf(habitsReadA).length;
    await notifier(t).reload();
    await settleReal(t, rounds: 14);
    expect(sentOf(habitsReadA).length, reads + 1,
        reason: 'premise: the reload asked once');
    expect(listOf(t).hasValue, isTrue, reason: 'premise: the reload drew');
    for (final a in out) {
      expect(a(), isNull,
          reason: 'premise: the write is still out when the reload draws');
    }
  }

  /// h2 stored done, h1 not; h1's write ([start]) is out, held; reload()
  /// draws fully (h1's old row); the server commits [committed] and the
  /// write SAVES. Checks every premise; returns the write's answer.
  Future<bool? Function()> saveAfterReloadDrew(WidgetTester t,
      {required Future<bool> Function() start,
      required Map<String, Object?> sentJson,
      required Map<String, Object?> committed,
      Completer<void> Function()? beforeRelease}) async {
    final writeHeld = holdNext(writeOfH1);
    await mount(t);
    expect(rowOf(t, h1), (done: false, value: 0),
        reason: 'premise: h1 drawn not done at mount');
    expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 drawn done');
    expect(pointsSet(), isEmpty, reason: 'premise: nothing counted at mount');

    final answer = said(start());
    await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
        what: "h1's write is out");
    for (final e in sentJson.entries) {
      expect(sentOf(writeOfH1).single.json[e.key], e.value,
          reason: 'premise: the write sends ${e.key} ${e.value}');
    }

    await reloadDrawsWhileOut(t, [answer]);
    expect(rowOf(t, h1), (done: false, value: 0),
        reason: "premise: the reload drew h1's PRE-write row");
    expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 drawn done');

    server.tables['habit_logs'] = [committed, log(h2)];
    beforeRelease?.call();
    writeHeld.complete();
    await pumpUntil(t, () => answer() != null, what: "h1's write answers");
    await settleReal(t, rounds: 14);
    expect(answer(), isTrue, reason: "premise: h1's write SAVED");
    expect(sentOf(writeOfH1).length, 1,
        reason: 'premise: one write of h1, nothing else');
    expectNoHabitFailure();
    return answer;
  }

  group('M32 · LC-4: a count taken from a drawn row older than the save', () {
    testWidgets(
        'C-tick: a reload draws while a tick of h1 is out; the tick saves: '
        'the day is SET to 20 (2 of 2) and habits_all is given', (t) async {
      await saveAfterReloadDrew(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1));
      await pumpUntil(t, () => drawnOf(t, h1).isCompletedToday,
          what: "LC-3's re-read draws h1 done");
      await settleReal(t, rounds: 14);
      expect(rowOf(t, h1), (done: true, value: 9),
          reason: "premise (LC-3): the re-read shows h1 as saved");

      expect(
          {'points': pointsSet(), 'awards': awards()},
          {
            'points': [20],
            'awards': ['habit_complete:$h1', 'habits_all'],
          },
          reason: 'expected: h1 SAVED done and h2 is done: the day is 2 of 2 '
              '(20), not 1 of 2 as counted from the pre-write drawn row; '
              'habit_complete for h1, and habits_all: every habit is done and '
              'no write is out');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'C-value: a reload draws while a value step 9 of 9 of h1 (crossing) '
        'is out; it saves: the day is SET to 20 and habits_all is given',
        (t) async {
      await saveAfterReloadDrew(t,
          start: () => notifier(t).updateValue(h1, 9),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1));
      await pumpUntil(t, () => drawnOf(t, h1).isCompletedToday,
          what: "LC-3's re-read draws h1 done");
      await settleReal(t, rounds: 14);
      expect(rowOf(t, h1), (done: true, value: 9),
          reason: "premise (LC-3): the re-read shows h1 as saved");

      expect(
          {'points': pointsSet(), 'awards': awards()},
          {
            'points': [20],
            'awards': ['habit_complete:$h1', 'habits_all'],
          },
          reason: 'expected: the step crossed and SAVED, h2 is done: 2 of 2 '
              '(20); habit_complete for h1, and habits_all');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'C-two: a reload draws while ticks of h1 and h2 are out; h2 saves, '
        'then h1: the day is SET to 10, then 20, and habits_all once',
        (t) async {
      server.tables['habit_logs'] = []; // neither done
      final h1Held = holdNext(writeOfH1);
      final h2Held = holdNext(writeOfH2);
      await mount(t);
      expect(rowOf(t, h1).done, isFalse, reason: 'premise: h1 not done');
      expect(rowOf(t, h2).done, isFalse, reason: 'premise: h2 not done');

      final tick1 = said(notifier(t).toggleComplete(h1));
      final tick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(
          t,
          () =>
              sentOf(writeOfH1).length == 1 && sentOf(writeOfH2).length == 1,
          what: 'both ticks are out');
      expect(sentOf(writeOfH1).single.json['completed'], isTrue,
          reason: 'premise');
      expect(sentOf(writeOfH2).single.json['completed'], isTrue,
          reason: 'premise');

      await reloadDrawsWhileOut(t, [tick1, tick2]);
      expect(rowOf(t, h1).done, isFalse,
          reason: "premise: the reload drew h1's pre-write row");
      expect(rowOf(t, h2).done, isFalse,
          reason: "premise: the reload drew h2's pre-write row");

      // h2 commits and saves; h1 is still out.
      server.tables['habit_logs'] = [log(h2)];
      h2Held.complete();
      await pumpUntil(t, () => tick2() != null, what: "h2's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick2(), isTrue, reason: "premise: h2's tick SAVED");
      expect(tick1(), isNull, reason: "premise: h1's tick is still out");
      final afterH2 = [...pointsSet()];

      // h1 commits and saves.
      server.tables['habit_logs'] = [log(h1), log(h2)];
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: "premise: h1's tick SAVED");
      expectNoHabitFailure();
      await pumpUntil(
          t,
          () =>
              drawnOf(t, h1).isCompletedToday &&
              drawnOf(t, h2).isCompletedToday,
          what: "LC-3's re-read draws both done");
      await settleReal(t, rounds: 14);

      // Deep comparison (a map of lists): a record compares its lists by
      // identity.
      expect(
          {'afterH2': afterH2, 'points': pointsSet(), 'awards': awards()},
          {
            'afterH2': [10],
            'points': [10, 20],
            'awards': ['habit_complete:$h2', 'habit_complete:$h1', 'habits_all'],
          },
          reason: "expected: at h2's save the server has h2 done and h1 not "
              "(1 of 2: 10); at h1's save both are done (2 of 2: 20). h2's "
              "save was confirmed after the drawn read was asked; by h1's save "
              "its write is over and its `_memberSaved` entry is forgotten. "
              'habits_all once, at the save that made every habit done with '
              'no write out');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "R: a reload draws while h2's untick and h1's tick are out; h1 saves "
        "(marking h2's write), then h2 is refused: h1's count and h2's "
        'recount both SET 20', (t) async {
      final h1Held = holdNext(writeOfH1);
      final h2Held = holdNext(writeOfH2);
      // The answer is decided when the request arrives: refused from now.
      server.failing = writeOfH2;
      await mount(t);
      expect(rowOf(t, h1).done, isFalse, reason: 'premise: h1 not done');
      expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 done');

      final untick2 = said(notifier(t).toggleComplete(h2));
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(
          t,
          () =>
              sentOf(writeOfH1).length == 1 && sentOf(writeOfH2).length == 1,
          what: 'both writes are out');
      expect(sentOf(writeOfH2).single.json['completed'], isFalse,
          reason: 'premise: h2 is unticked');
      expect(sentOf(writeOfH1).single.json['completed'], isTrue,
          reason: 'premise: h1 is ticked');

      await reloadDrawsWhileOut(t, [untick2, tick1]);
      expect(rowOf(t, h1).done, isFalse,
          reason: "premise: the reload drew h1's pre-write row");
      expect(rowOf(t, h2).done, isTrue,
          reason: "premise: the reload drew h2's server row (done; the "
              'untick is not committed)');

      // h1 commits and saves; its count marks h2's write (B9F1-R7).
      server.tables['habit_logs'] = [log(h1), log(h2)];
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: "premise: h1's tick SAVED");
      expect(untick2(), isNull, reason: "premise: h2's untick is still out");
      expect(pointsSet(), hasLength(1),
          reason: "premise: h1's save counted the day once");

      // h2's untick is refused: B7 puts h2 back; its recount follows h1's
      // count.
      h2Held.complete();
      await pumpUntil(t, () => untick2() != null, what: "h2's untick answers");
      await settleReal(t, rounds: 14);
      expect(untick2(), isFalse, reason: "premise: h2's untick was REFUSED");
      expect(
          reported
              .map((f) => f.origin)
              .where((o) => o.startsWith('LiveHabitNotifier')),
          ['LiveHabitNotifier.toggleComplete'],
          reason: "premise: only h2's untick failed");
      expect(pointsSet(), hasLength(2),
          reason: "premise: h2's recount (marked by h1's count) SET the day");
      await pumpUntil(t, () => drawnOf(t, h1).isCompletedToday,
          what: "LC-3's re-read draws h1 done");
      await settleReal(t, rounds: 14);
      expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 shown done');

      expect(
          {'points': pointsSet(), 'awards': awards()},
          {
            'points': [20, 20],
            'awards': ['habit_complete:$h1'],
          },
          reason: "expected: at h1's save the server has h1 done and h2 done "
              "(the untick never committed): 20; h2's recount, with h2 as it "
              'last saved (done) and h1 as it SAVED (done): 20. Taken from '
              'the drawn pre-write row of h1, both are 10. Awards (guard): '
              "no habits_all — h2's write was out when h1 counted (without "
              'the reload the count sees its untick; LC-2 S-1(a)); a recount '
              'never awards');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "V-basis: after C-tick, with LC-3's re-read held (the stale row "
        'still drawn), h1 is set to 5 (below target) and saves: the day is '
        'counted again (SET 20, then 10)', (t) async {
      late Completer<void> rereadHeld;
      late int readsBefore;
      await saveAfterReloadDrew(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1),
          beforeRelease: () {
            readsBefore = sentOf(habitsReadA).length;
            return rereadHeld = holdNext(habitsReadA);
          });
      await pumpUntil(t, () => sentOf(habitsReadA).length == readsBefore + 1,
          what: "LC-3's re-read is asked (held)");
      expect(rowOf(t, h1), (done: false, value: 0),
          reason: "premise: the stale row is still drawn (re-read held)");
      final countsAfterTick = pointsSet().length;
      expect(countsAfterTick, 1, reason: 'premise: the tick counted once');

      server.tables['habit_logs'] = [log(h1, value: 5), log(h2)];
      final step = said(notifier(t).updateValue(h1, 5));
      await pumpUntil(t, () => step() != null, what: 'the step answers');
      await settleReal(t, rounds: 14);
      expect(step(), isTrue, reason: 'premise: the step SAVED');
      expect(sentOf(writeOfH1).length, 2, reason: 'premise: tick + step');
      expect(sentOf(writeOfH1).last.json['value'], 5, reason: 'premise');
      expect(sentOf(writeOfH1).last.json['completed'], isFalse,
          reason: 'premise: the step leaves h1 below its target');

      rereadHeld.complete();
      await settleReal(t, rounds: 20);
      expectNoHabitFailure();
      expect(rowOf(t, h1), (done: false, value: 5),
          reason: 'premise (LC-3): h1 finally shown as it last saved');

      expect(pointsSet(), [20, 10],
          reason: "expected: the tick's save makes the day 2 of 2 (20); the "
              'step moves h1 from SAVED done to not done, which changes the '
              "day: 1 of 2 (10). The step's basis was the stale drawn row "
              '("not done"), so it was not seen to cross');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    // ── Phase 2 (fix) scenarios ────────────────────────────────────────────

    testWidgets(
        "f1: after C-tick (LC-3's re-read held), an optimistic step of h1 to "
        "5 is out when h2's untick saves: h1 is counted as SHOWN (not done), "
        'never replaced by its earlier confirmed save', (t) async {
      late Completer<void> rereadHeld;
      late int readsBefore;
      await saveAfterReloadDrew(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1),
          beforeRelease: () {
            readsBefore = sentOf(habitsReadA).length;
            return rereadHeld = holdNext(habitsReadA);
          });
      await pumpUntil(t, () => sentOf(habitsReadA).length == readsBefore + 1,
          what: "LC-3's re-read is asked (held)");
      expect(pointsSet(), [20], reason: "premise (fix): the tick's count");
      expect(rowOf(t, h1).done, isFalse,
          reason: 'premise: the read row (stale) is still drawn');

      // h1 is set to 5 (below target): optimistic, held (a newer write of
      // h1, unsaved). (A toggle would build on the stale drawn "not done"
      // and send a tick: the display class, WS-C spec C.5 #3.)
      final untickHeld = holdNext(writeOfH1);
      final untick1 = said(notifier(t).updateValue(h1, 5));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 2,
          what: "h1's step is out");
      expect(sentOf(writeOfH1).last.json['completed'], isFalse,
          reason: 'premise: the step leaves h1 below its target');
      expect(rowOf(t, h1), (done: false, value: 5),
          reason: 'premise: h1 shown with the optimistic step');

      // h2 is unticked and saves while h1's untick is out.
      server.tables['habit_logs'] = [log(h1)];
      final untick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => untick2() != null, what: "h2's untick answers");
      await settleReal(t, rounds: 14);
      expect(untick2(), isTrue, reason: "premise: h2's untick SAVED");
      expect(untick1(), isNull, reason: "premise: h1's step is still out");
      final atH2 = [...pointsSet()];

      server.tables['habit_logs'] = [log(h1, value: 5)];
      untickHeld.complete();
      await pumpUntil(t, () => untick1() != null, what: "h1's step answers");
      rereadHeld.complete();
      await settleReal(t, rounds: 20);
      expect(untick1(), isTrue, reason: "premise: h1's step SAVED");
      expectNoHabitFailure();

      expect(
          {'atH2': atH2, 'points': pointsSet(), 'awards': awards()},
          {
            'atH2': [20, 0],
            'points': [20, 0, 0],
            'awards': ['habit_complete:$h1', 'habits_all'],
          },
          reason: "expected: at h2's save h1 is drawn with its OPTIMISTIC "
              'step to 5 (a row changed here since the draw), counted as '
              'shown (the existing B9 rule, guarded by its mark): 0 of 2. '
              'Replaced by its earlier confirmed save (done) it would be 10. '
              'Then the step saves; it crosses from that SAVED done (the '
              'count basis): 0');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'f2: B7 restore — a double tap of h1 (tick out, untick queued); a '
        'reload draws; the tick saves; the untick is REFUSED: h1 is shown as '
        'B7 puts it back (its saved tick) and counted as shown', (t) async {
      final tickHeld = holdNext(writeOfH1);
      await mount(t);
      expect(rowOf(t, h1).done, isFalse, reason: 'premise: h1 not done');
      expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 done');

      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: "h1's tick is out");
      final untick1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(sentOf(writeOfH1).length, 1,
          reason: 'premise: the untick waits behind the tick');

      await reloadDrawsWhileOut(t, [tick1, untick1]);
      final readRow = drawnOf(t, h1);
      expect(rowOf(t, h1).done, isFalse,
          reason: "premise: the reload drew h1's pre-write row");

      // The tick commits and saves; the untick is refused when it arrives.
      server.tables['habit_logs'] = [log(h1), log(h2)];
      server.failing = (s) => writeOfH1(s) && sentOf(writeOfH1).length == 2;
      tickHeld.complete();
      await pumpUntil(t, () => tick1() != null && untick1() != null,
          what: 'both answer');
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: "premise: h1's tick SAVED");
      expect(untick1(), isFalse, reason: "premise: h1's untick was REFUSED");
      expect(sentOf(writeOfH1).last.json['completed'], isFalse,
          reason: 'premise: the refused write was the untick');
      await settleReal(t, rounds: 14);

      final h = drawnOf(t, h1);
      expect(
          {
            'shown': (done: h.isCompletedToday, value: h.currentValue),
            'readRow': identical(h, readRow),
            'points': pointsSet(),
            'awards': awards(),
          },
          {
            'shown': (done: true, value: 9),
            'readRow': false,
            'points': [20, 20],
            'awards': ['habit_complete:$h1'],
          },
          reason: "expected: the tick's count: h1 as its save left it (the "
              'drawn row predates it) and h2 done: 20; B7 puts h1 back to '
              'what the run last saved (done; not the read row) and the '
              "untick's recount counts 20. No habits_all at the tick's count: "
              'a newer write of h1 (the untick) followed it while h1 was '
              'drawn with its read row (LC-4 guard; S-1(a) stance)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'g: a save confirmed BEFORE the read now drawn was asked is not '
        'overlaid: the read row (changed elsewhere since) is counted',
        (t) async {
      server.tables['habit_logs'] = []; // neither done
      await mount(t);

      server.tables['habit_logs'] = [log(h1)];
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => tick1() != null, what: "h1's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: "premise: h1's tick SAVED");
      expect(pointsSet(), [10], reason: 'premise: 1 of 2');

      // Unticked elsewhere (another device); a reload asked after the save
      // draws it.
      server.tables['habit_logs'] = [];
      final reads = sentOf(habitsReadA).length;
      await notifier(t).reload();
      await settleReal(t, rounds: 14);
      expect(sentOf(habitsReadA).length, reads + 1,
          reason: 'premise: the reload asked once, no re-read');
      expect(rowOf(t, h1).done, isFalse,
          reason: 'premise: the reload drew h1 not done');

      server.tables['habit_logs'] = [log(h2)];
      final tick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => tick2() != null, what: "h2's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick2(), isTrue, reason: "premise: h2's tick SAVED");
      expectNoHabitFailure();

      expect(
          {'points': pointsSet(), 'awards': awards()},
          {
            'points': [10, 10],
            'awards': ['habit_complete:$h1', 'habit_complete:$h2'],
          },
          reason: "expected: h1's save was confirmed before the reload was "
              'asked, so the read already holds it (here: unticked since): '
              'h1 counted as drawn, 1 of 2; no habits_all');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "h: account switch — A's tick saves after B signed in: nothing of "
        "A's is counted, and B's count is taken from B's rows only",
        (t) async {
      final hb = 'hb-m32lc4-$tests';
      server.tables['client_habits'] = [
        habit(h1, memberA),
        habit(h2, memberA),
        habit(hb, memberB),
      ];
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      final answer = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: "h1's tick is out");
      await reloadDrawsWhileOut(t, [answer]);
      expect(rowOf(t, h1).done, isFalse,
          reason: "premise: A's reload drew h1's pre-write row");

      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      expect(listOf(t).requireValue.map((h) => h.id), [hb],
          reason: "premise: B's list draws B's habit only");
      final from = server.log.length;

      // A's tick commits and SAVES after the switch.
      server.tables['habit_logs'] = [log(h1), log(h2)];
      writeHeld.complete();
      await pumpUntil(t, () => answer() != null, what: "A's tick answers");
      await settleReal(t, rounds: 14);
      expect(
          [
            for (final s in server.log.skip(from))
              if ((s.table == 'daily_scores' && s.isWrite) ||
                  s.table == 'award_points')
                s,
          ],
          isEmpty,
          reason: "premise: A's save counted nothing after the switch");

      // B ticks B's habit; it saves.
      server.tables['habit_logs'] = [
        log(h1),
        log(h2),
        {...log(hb), 'user_id': memberB},
      ];
      final tickB = said(notifier(t).toggleComplete(hb));
      await pumpUntil(t, () => tickB() != null, what: "B's tick answers");
      await settleReal(t, rounds: 14);
      expect(tickB(), isTrue, reason: "premise: B's tick SAVED");

      final pointsB = [
        for (final s in server.log)
          if (s.table == 'daily_scores' && s.isWrite && s.who == memberB)
            switch (jsonDecode(s.body)) {
              final List<Object?> l => (l.first as Map)['habits_points'],
              final Map<String, Object?> m => m['habits_points'],
              _ => null,
            },
      ];
      expect(
          {'pointsA': pointsSet(), 'pointsB': pointsB},
          {
            'pointsA': <Object?>[],
            'pointsB': [20],
          },
          reason: "expected: nothing counted for A after the switch; B's day "
              "from B's one habit (1 of 1: 20), with nothing of A's "
              'confirmed saves overlaid (the overlay is per list, and a list '
              'is one member\'s)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'i: CONTROL, OWNER ITEM O-LC2-2 (LC-4 finding 6, NOT decided, not '
        "changed): outside the race, h2's tick is out and SHOWN done when "
        "h1's tick saves: habits_all is given today", (t) async {
      server.tables['habit_logs'] = []; // neither done
      final h2Held = holdNext(writeOfH2);
      await mount(t);

      final tick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => sentOf(writeOfH2).length == 1,
          what: "h2's tick is out");
      expect(rowOf(t, h2).done, isTrue,
          reason: "premise: h2 shown done (optimistic, unsaved)");

      server.tables['habit_logs'] = [log(h1)];
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => tick1() != null, what: "h1's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: "premise: h1's tick SAVED");
      expect(tick2(), isNull, reason: "premise: h2's tick is still out");

      // Pins TODAY's behaviour; whether it should be withheld is owner item
      // O-LC2-2 (not a decision taken here).
      expect(
          {'points': pointsSet(), 'awards': awards()},
          {
            'points': [20],
            'awards': ['habit_complete:$h1', 'habits_all'],
          },
          reason: "CONTROL (owner item O-LC2-2): today h1's count takes h2's "
              'optimistic, unsaved tick as done and gives habits_all. LC-4 '
              'does not change this');

      server.tables['habit_logs'] = [log(h1), log(h2)];
      h2Held.complete();
      await pumpUntil(t, () => tick2() != null, what: "h2's tick answers");
      await settleReal(t, rounds: 14);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    // ── Fix round 2 (security F-1/F-2, QA findings 1 and 4) ───────────────

    testWidgets(
        "j: (L11) after C-tick, with LC-3's re-read held, a step of h1 to 5 "
        'is out and a step to 9 queues in the same run; both save: the '
        'second is judged from the first, not the stale basis, and counts '
        '(three counts)', (t) async {
      late Completer<void> rereadHeld;
      late int readsBefore;
      await saveAfterReloadDrew(t,
          start: () => notifier(t).toggleComplete(h1),
          sentJson: {'completed': true, 'value': 9},
          committed: log(h1),
          beforeRelease: () {
            readsBefore = sentOf(habitsReadA).length;
            return rereadHeld = holdNext(habitsReadA);
          });
      await pumpUntil(t, () => sentOf(habitsReadA).length == readsBefore + 1,
          what: "LC-3's re-read is asked (held)");
      expect(rowOf(t, h1), (done: false, value: 0),
          reason: 'premise: the stale read row is still drawn (re-read held)');
      expect(pointsSet(), [20], reason: "premise (fix): the tick's count");

      // Step 1 (5, below target) out and held; step 2 (9, at target) queues
      // behind it in the SAME run (not sent).
      final step1Held = holdNext(writeOfH1);
      final step1 = said(notifier(t).updateValue(h1, 5));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 2,
          what: 'step 1 is out');
      final step2 = said(notifier(t).updateValue(h1, 9));
      await settleReal(t, rounds: 4);
      expect(sentOf(writeOfH1).length, 2,
          reason: 'premise: step 2 waits in the run behind step 1');
      expect(sentOf(writeOfH1).last.json['value'], 5, reason: 'premise');

      server.tables['habit_logs'] = [log(h1), log(h2)];
      step1Held.complete();
      await pumpUntil(t, () => step1() != null && step2() != null,
          what: 'both steps answer');
      await settleReal(t, rounds: 14);
      expect((step1(), step2()), (true, true),
          reason: 'premise: both steps SAVED');
      expect(
          [for (final s in sentOf(writeOfH1)) s.json['value']], [9, 5, 9],
          reason: 'premise: tick, step 1, step 2 — one write each');
      expect(sentOf(writeOfH1).last.json['completed'], isTrue,
          reason: 'premise: step 2 reaches the target');

      rereadHeld.complete();
      await settleReal(t, rounds: 20);
      expectNoHabitFailure();
      expect(rowOf(t, h1), (done: true, value: 9),
          reason: 'premise (LC-3): h1 finally shown as it last saved');

      // Three counts. Step 1 crosses down from this list's confirmed save
      // (done; the count basis), so it counts; it counts the list as DRAWN
      // ([_scoreSaved]), where h1 already shows step 2's optimistic 9 (the
      // existing B9 rule, guarded by step 2's mark; as in f1): 20. Step 2 is
      // judged from what step 1 SAVED ([_ValueWrites.last]: 5, not done),
      // crosses back up and counts: 20 (the server's 2 of 2). Were the basis
      // kept after step 1 saved (L11), step 2 would be judged from the stale
      // "done", "not cross", and NOT count: [20, 20].
      expect(pointsSet(), [20, 20, 20],
          reason: "expected: the tick's count, step 1's count and step 2's "
              "count (step 2 judged from step 1's SAVE, not the stale basis)");

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "k: (seededFromDrawn) a double tap of h1 (tick out, untick queued); a "
        'reload draws; the tick saves, the untick is still out; a step to 9 '
        "starts: it is judged from the run's shared last save, not the "
        'overlay, and counts (three counts)', (t) async {
      final tickHeld = holdNext(writeOfH1);
      final untickHeld =
          hold((s) => writeOfH1(s) && sentOf(writeOfH1).length == 2);
      await mount(t);
      expect(rowOf(t, h1).done, isFalse, reason: 'premise: h1 not done');
      expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 done');

      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: "h1's tick (T1) is out");
      final untick1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(sentOf(writeOfH1).length, 1,
          reason: 'premise: the untick (T2) waits behind the tick');

      await reloadDrawsWhileOut(t, [tick1, untick1]);
      final readRow = drawnOf(t, h1);
      expect(rowOf(t, h1).done, isFalse,
          reason: "premise: the reload drew h1's pre-write row");

      // T1 commits and saves; T2 is then sent and held.
      server.tables['habit_logs'] = [log(h1), log(h2)];
      tickHeld.complete();
      await pumpUntil(t, () => tick1() != null && sentOf(writeOfH1).length == 2,
          what: 'T1 answers and T2 is out');
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: 'premise: T1 SAVED');
      expect(untick1(), isNull, reason: 'premise: T2 is still out');
      expect(sentOf(writeOfH1).last.json['completed'], isFalse,
          reason: 'premise: T2 is the untick');
      expect(identical(drawnOf(t, h1), readRow), isTrue,
          reason: "premise: h1 is still drawn with the read's row (so this "
              "list's confirmed T1 is newer than it: the overlay differs)");
      expect(pointsSet(), [20], reason: "premise: T1's count");

      // A value run starts on the read row while T2 (this list's) is out.
      final step = said(notifier(t).updateValue(h1, 9));
      await settleReal(t, rounds: 4);
      expect(sentOf(writeOfH1).length, 2,
          reason: 'premise: the step waits behind T2');

      // T2 commits and saves; the step is then sent and saves.
      server.tables['habit_logs'] = [log(h1), log(h2)];
      untickHeld.complete();
      await pumpUntil(t, () => untick1() != null && step() != null,
          what: 'T2 and the step answer');
      await settleReal(t, rounds: 20);
      expect((untick1(), step()), (true, true),
          reason: 'premise: T2 and the step SAVED');
      expect(
          [for (final s in sentOf(writeOfH1)) s.json['completed']],
          [true, false, true],
          reason: 'premise: T1 tick, T2 untick, step to 9 — in that order');
      expectNoHabitFailure();

      // Three counts. T1's save: 2 of 2 (20). T2's save counts the list as
      // DRAWN ([_scoreSaved]), where h1 shows the step's optimistic 9 (the
      // existing B9 rule, guarded by the step's mark): 20. The step was
      // started while T2 (this list's) was out, so it is NOT seeded from the
      // drawn row: no count basis; it is judged from the run's shared last
      // save — T2's (not done) — crosses and counts: 20 (the server's 2 of
      // 2). With `seededFromDrawn` forced true it would take this list's T1
      // overlay (done) as its basis, "not cross", and NOT count: [20, 20].
      expect(pointsSet(), [20, 20, 20],
          reason: "expected: T1's count, T2's count and the step's count (the "
              "step judged from T2's save, not T1's overlay)");

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "l: (QA finding 4, L8) a double tap of h1; a reload draws; tick and "
        "untick BOTH save while h1 is drawn with the read row (LC-3's re-read "
        "held); then h2's untick saves: h1 counts as its NEWEST save (SET "
        '20, 10, 0)', (t) async {
      final tickHeld = holdNext(writeOfH1);
      await mount(t);
      expect(rowOf(t, h1).done, isFalse, reason: 'premise: h1 not done');
      expect(rowOf(t, h2).done, isTrue, reason: 'premise: h2 done');

      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: "h1's tick is out");
      final untick1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(sentOf(writeOfH1).length, 1,
          reason: 'premise: the untick waits behind the tick');

      await reloadDrawsWhileOut(t, [tick1, untick1]);
      final readRow = drawnOf(t, h1);
      expect(rowOf(t, h1).done, isFalse,
          reason: "premise: the reload drew h1's pre-write row");

      final readsBefore = sentOf(habitsReadA).length;
      final rereadHeld = holdNext(habitsReadA);
      server.tables['habit_logs'] = [log(h2)]; // tick then untick committed
      tickHeld.complete();
      await pumpUntil(t, () => tick1() != null && untick1() != null,
          what: 'both answer');
      await settleReal(t, rounds: 14);
      expect((tick1(), untick1()), (true, true),
          reason: 'premise: tick and untick both SAVED');
      await pumpUntil(t, () => sentOf(habitsReadA).length == readsBefore + 1,
          what: "LC-3's re-read is asked (held)");
      expect(identical(drawnOf(t, h1), readRow), isTrue,
          reason: "premise: h1 is still drawn with the read's row");
      expect(pointsSet(), hasLength(2),
          reason: 'premise: tick and untick each counted');

      // h2 is unticked and saves while h1 is still the read row.
      server.tables['habit_logs'] = [];
      final untick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => untick2() != null, what: "h2's untick answers");
      await settleReal(t, rounds: 14);
      expect(untick2(), isTrue, reason: "premise: h2's untick SAVED");

      rereadHeld.complete();
      await settleReal(t, rounds: 20);
      expectNoHabitFailure();
      expect((rowOf(t, h1).done, rowOf(t, h2).done), (false, false),
          reason: 'premise (LC-3): both finally shown as saved');

      expect(pointsSet(), [20, 10, 0],
          reason: "expected: the tick's save 2 of 2 (20); the untick's save "
              "1 of 2 (10); at h2's untick h1 is counted as this list's NEWEST "
              'confirmed save (the untick: not done): 0 of 2. Kept as the '
              "older save (the tick: done) it would be 10");

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}
