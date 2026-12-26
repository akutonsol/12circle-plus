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

// Mission 32 · LC-1 (phase 1 proved it; phase 2 fixed it).
//
// The defect (pre-existing; M32 QF8-iv security review, finding 2): a value
// series that started behind a tick that had not saved yet took the
// OPTIMISTIC drawn habit (done) as `series.saved` (habit_provider.dart
// `updateValue`: `_ValueWrites(habit, ...)`, `habit = _mine(habitId)`), and
// `_writeValues` measured each step's crossing from it. If the tick was then
// refused, a step reaching the target "did not cross" and took no count.
// Phase 1 (log eng_lc1_prove1) failed at the CH-1 assertion: Expected [10],
// Actual [].
//
// LC-1 fixed this: each step's crossing is measured, when the step is sent,
// from what this list's run of writes of the habit last SAVED
// (`series.last.habit`; before any has saved, the habit as drawn before the
// run's first write), never from an optimistic state. Kept to the same list
// and generation (behind another list's write, as before: WS-C spec C.5 #1).
//
// M18 · CH-1 (test/unit/m18_habit_value_awards_test.dart header; habit
// provider `_scoreSaved` doc): "a saved value that moves the habit from not
// done to done awards exactly what the tick awards". Here the only habit_logs
// row of h1 that SAVED is done@10, and nothing saved h1 done before it, so the
// day is counted with h1 done and the tick's awards are given: habit_complete
// for h1 (award_points RPC), and habits_all when every habit is then done.
//
// Trace (target 9, two habits h1 and h2: 0 / 10 / 20 habits_points):
//   1. tick h1 (write 1: 9, done), held; it will be refused.
//   2. updateValue(h1, 10): the series waits behind the tick (h1 drawn done:
//      optimistic, 10).
//   3. the tick is refused: the series follows it, so nothing is put back or
//      said (it answers true); the failure is reported; no recount (no mark).
//   4. step 10 (write 2) saves: completed true, value 10. Measured from what
//      the run last saved (h1 as drawn before the tick: not done) it crosses:
//      habits_points SET 10 (1 of 2), habit_complete for h1, no habits_all.
//   Variant: h2 is already stored done: SET 20, habit_complete, habits_all.
//
// MOCKED: support/coach_tools_server.dart (real auth; a held answer is the
// one true when the request arrived), as m32_qf8iv_marked_value_series_test.
// habit_logs is empty unless a test stores a row: a read draws what it holds.
// The fake stores no write; "the final row" is the last habit_logs write of h1
// that was not refused (an upsert on habit_id,logged_date).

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

  setUp(() {
    h1 = 'h1-m32lc1-${++tests}';
    h2 = 'h2-m32lc1-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
  });
  tearDown(resetFailureSink);

  bool habitWriteBy(Sent s, String id, String who) =>
      s.table == 'habit_logs' &&
      s.method == 'POST' &&
      s.who == who &&
      s.json['habit_id'] == id;
  bool Function(Sent) writeOf(String id) => (s) => habitWriteBy(s, id, memberA);
  bool scoreWriteA(Sent s) =>
      s.table == 'daily_scores' && s.isWrite && s.who == memberA;

  int numberOf(Sent s, bool Function(Sent) kind) =>
      server.log.where(kind).toList().indexOf(s) + 1;

  List<Sent> sentOf(bool Function(Sent) kind) =>
      server.log.where(kind).toList();

  List<Object?> written(bool Function(Sent) kind) =>
      [for (final s in sentOf(kind)) s.json['value']];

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

  void refuse(Map<String, Set<int>> writes) {
    server.failing = (s) {
      for (final MapEntry(key: id, value: numbers) in writes.entries) {
        final kind = writeOf(id);
        if (kind(s) && numbers.contains(numberOf(s, kind))) return true;
      }
      return false;
    };
  }

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  Completer<void> holdNth(bool Function(Sent) kind, int n) =>
      hold((s) => kind(s) && server.log.where(kind).length == n);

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
  Habit drawnOf(WidgetTester t, String id) => live(t)
      .read(liveHabitNotifierProvider)
      .requireValue
      .firstWhere((h) => h.id == id);

  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  int reportedFrom(String where) =>
      reported.where((f) => f.origin == 'LiveHabitNotifier.$where').length;

  /// What [who]'s award_points calls asked for, in the order sent
  /// (`p_action`, then `:p_ref_id` when there is one).
  List<String> awardsBy(String who) => [
        for (final s in server.log)
          if (s.table == 'award_points' && s.who == who)
            [
              s.json['p_action'],
              if (s.json['p_ref_id'] != null) s.json['p_ref_id'],
            ].join(':'),
      ];

  String today() => DateTime.now().toIso8601String().split('T')[0];

  /// [id] is stored done (9) from now on: a read draws it done.
  Map<String, Object?> storedDone(String id) => {
        'habit_id': id,
        'user_id': memberA,
        'logged_date': today(),
        'value': 9,
        'completed': true,
      };

  /// h2 is stored done (9) from now on: a read draws it done.
  void storeH2Done() => server.tables['habit_logs'] = [storedDone(h2)];

  /// What A's scoring sent, in the order sent: each day's count as
  /// `habits_points=<n>`, each award_points call as in [awardsBy].
  List<String> scoring() => [
        for (final s in server.log)
          if (scoreWriteA(s))
            'habits_points=${switch (jsonDecode(s.body)) {
              final List<Object?> l => (l.first as Map)['habits_points'],
              final Map<String, Object?> m => m['habits_points'],
              _ => null,
            }}'
          else if (s.table == 'award_points' && s.who == memberA)
            [
              s.json['p_action'],
              if (s.json['p_ref_id'] != null) s.json['p_ref_id'],
            ].join(':'),
      ];

  /// The LC-1 scenario: h1's tick is out and refused; h1's series step 10
  /// waits behind it and saves (done@10). Checks every premise; returns
  /// with step 10 answered and settled.
  Future<void> seriesBehindRefusedTick(WidgetTester t,
      {required bool h2Done}) async {
    refuse({
      h1: {1},
    });
    if (h2Done) storeH2Done();
    final tickHeld = holdNth(writeOf(h1), 1);
    final tenHeld = holdNth(writeOf(h1), 2);
    await mount(t);
    expect(drawnOf(t, h1).isCompletedToday, isFalse,
        reason: 'premise: nothing stored for h1, drawn not done');
    expect(drawnOf(t, h2).isCompletedToday, h2Done,
        reason: 'premise: h2 drawn as stored');

    // 1. h1's tick (write 1) is out, held.
    final tick = said(notifier(t).toggleComplete(h1));
    await pumpUntil(t, () => written(writeOf(h1)).length == 1,
        what: "h1's tick is out");
    expect(drawnOf(t, h1).isCompletedToday, isTrue,
        reason: 'premise: the tick is drawn done (optimistic)');

    // 2. h1's value series starts behind the tick.
    final ten = said(notifier(t).updateValue(h1, 10));
    await settleReal(t, rounds: 4);
    expect(written(writeOf(h1)), [9],
        reason: 'premise: the series waits behind the tick');
    expect(drawnOf(t, h1).currentValue, 10, reason: 'premise: drawn 10');

    // 3. The tick is refused. The series follows it: nothing put back or
    //    said; the failure is reported.
    final toggleFailures = reportedFrom('toggleComplete');
    tickHeld.complete();
    await pumpUntil(t, () => written(writeOf(h1)).length == 2,
        what: 'the tick is refused; step 10 is out');
    await settleReal(t, rounds: 6);
    final tickSent = sentOf(writeOf(h1)).first;
    expect(tickSent.json['completed'], isTrue,
        reason: 'premise: the tick was sent as done');
    expect(server.failing(tickSent), isTrue,
        reason: 'premise: the tick was refused by the server');
    expect(tick(), isTrue,
        reason: 'premise: the refused tick is followed: nothing said');
    expect(reportedFrom('toggleComplete'), greaterThan(toggleFailures),
        reason: "premise: the tick's refusal is reported");
    expect(pointsSet(), isEmpty, reason: 'premise: nothing has counted yet');
    expect(awardsBy(memberA), isEmpty,
        reason: 'premise: nothing has been awarded yet');

    // 4. Step 10 saves.
    final valueFailures = reportedFrom('updateValue');
    tenHeld.complete();
    await pumpUntil(t, () => ten() != null, what: 'step 10 answers');
    await settleReal(t, rounds: 10);
    expect(ten(), isTrue, reason: 'premise: step 10 saved (confirmed)');
    final tenSent = sentOf(writeOf(h1)).last;
    expect(written(writeOf(h1)), [9, 10],
        reason: 'premise: tick then step 10, nothing else of h1');
    expect(server.failing(tenSent), isFalse,
        reason: 'premise: step 10 was not refused');
    expect(tenSent.json['completed'], isTrue,
        reason: 'premise: the final (saved) row is done ...');
    expect(tenSent.json['value'], 10, reason: '... at 10');
    expect(reportedFrom('updateValue'), valueFailures,
        reason: 'premise: step 10 reported no failure');
    expect(drawnOf(t, h1).currentValue, 10,
        reason: 'premise: h1 drawn at 10');
    expect(drawnOf(t, h1).isCompletedToday, isTrue,
        reason: 'premise: h1 drawn done');
    expect(drawnOf(t, h2).isCompletedToday, h2Done,
        reason: 'premise: h2 untouched');
    expect(written(writeOf(h2)), isEmpty,
        reason: 'premise: nothing of h2 is written');
  }

  group('M32 · LC-1: a value series behind a refused tick', () {
    testWidgets(
        "LC-1: h1's tick is out and refused; h1's series step 10 waits behind "
        'it and saves (done@10); nothing else counts: habits_points must '
        'count h1 done (CH-1): SET 10 for 1 of 2 habits', (t) async {
      await seriesBehindRefusedTick(t, h2Done: false);

      // EXPECTED (M18 · CH-1): the only saved h1 row moved h1 from not done
      // (nothing saved before) to done, so the day is counted as a tick would
      // count it: h1 done, h2 not = 10.
      expect(pointsSet(), [10],
          reason: 'LC-1 (CH-1): step 10 saved h1 done@10 and nothing saved '
              'h1 done before it, so habits_points must be SET for 1 of 2 '
              'habits done (10); measured from the optimistic drawn tick, the '
              'step "does not cross" and the count is lost');
      expect(awardsBy(memberA), ['habit_complete:$h1'],
          reason: "LC-1 (CH-1): step 10 earns the tick's habit_complete for "
              'h1; not habits_all (h2 is not done)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'LC-1 (all done): h2 is stored done; the same refused tick and step '
        '10: SET 20, habit_complete for h1 and habits_all (CH-1)', (t) async {
      await seriesBehindRefusedTick(t, h2Done: true);

      expect(pointsSet(), [20],
          reason: 'LC-1 (CH-1): step 10 made h1 done with h2 done: 2 of 2');
      expect(awardsBy(memberA), ['habit_complete:$h1', 'habits_all'],
          reason: "LC-1 (CH-1): step 10 earns the tick's habit_complete for "
              'h1 and, every habit now done, habits_all');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  // Round 2 (LC-1 reviews: security finding 2, QA should-fix 1-2 and note 3,
  // UX should-fix 3). The same rule, from the other direction, twice in one
  // series, and the control that a saved tick is not counted twice.
  group('M32 · LC-1 round 2: un-tick, crossing twice, no double count', () {
    testWidgets(
        'LC-1 (un-tick): h1 is stored done and counted (10); its untick is '
        'out and refused; a series step 3 waits behind it and saves (not '
        'done): the day must be counted again with h1 not done: SET 0, no '
        'stale 10, no award', (t) async {
      // h1 stored done@9; the day counted with it (1 of 2 habits: 10).
      server.tables['habit_logs'] = [storedDone(h1)];
      server.tables['daily_scores'] = [
        {'user_id': memberA, 'score_date': today(), 'habits_points': 10},
      ];
      refuse({
        h1: {1},
      });
      final untickHeld = holdNth(writeOf(h1), 1);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: h1 is stored done, drawn done');
      expect(drawnOf(t, h1).currentValue, 9, reason: 'premise: drawn 9');
      expect(drawnOf(t, h2).isCompletedToday, isFalse,
          reason: 'premise: h2 not done');
      expect(server.tables['daily_scores']!.single['habits_points'], 10,
          reason: 'premise: the day is counted with h1 done (1 of 2: 10)');
      expect(pointsSet(), isEmpty, reason: 'premise: nothing counted yet');

      // 1. h1's untick (write 1) is out, held.
      final untick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's untick is out");
      final untickSent = sentOf(writeOf(h1)).single;
      expect(untickSent.json['completed'], isFalse,
          reason: 'premise: the untick was sent as not done');
      expect(untickSent.json['value'], 0, reason: 'premise: ... at 0');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: the untick is drawn not done (optimistic)');

      // 2. h1's value series (step 3) starts behind the untick.
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [0],
          reason: 'premise: the series waits behind the untick');
      expect(drawnOf(t, h1).currentValue, 3, reason: 'premise: drawn 3');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: drawn not done (3 of 9)');

      // 3. The untick is refused; the series follows it; step 3 saves.
      final toggleFailures = reportedFrom('toggleComplete');
      final valueFailures = reportedFrom('updateValue');
      untickHeld.complete();
      await pumpUntil(t, () => three() != null, what: 'step 3 answers');
      await settleReal(t, rounds: 10);
      expect(server.failing(untickSent), isTrue,
          reason: 'premise: the untick was refused by the server');
      expect(untick(), isTrue,
          reason: 'premise: the refused untick is followed: nothing said');
      expect(reportedFrom('toggleComplete'), greaterThan(toggleFailures),
          reason: "premise: the untick's refusal is reported");
      expect(three(), isTrue, reason: 'premise: step 3 saved (confirmed)');
      expect(written(writeOf(h1)), [0, 3],
          reason: 'premise: untick then step 3, nothing else of h1');
      final threeSent = sentOf(writeOf(h1)).last;
      expect(server.failing(threeSent), isFalse,
          reason: 'premise: step 3 was not refused');
      expect(threeSent.json['completed'], isFalse,
          reason: 'premise: the final (saved) row is not done ...');
      expect(threeSent.json['value'], 3, reason: '... at 3');
      expect(reportedFrom('updateValue'), valueFailures,
          reason: 'premise: step 3 reported no failure');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: h1 drawn not done');
      expect(drawnOf(t, h2).isCompletedToday, isFalse,
          reason: 'premise: h2 untouched');
      expect(written(writeOf(h2)), isEmpty,
          reason: 'premise: nothing of h2 is written');

      // EXPECTED (M18 · CH-1, the other direction): the last SAVED h1 row
      // (stored, before the run) was done; step 3 saved it not done, so the
      // day must be counted again with h1 not done: 0 of 2 = 0. On base
      // (c953e46 + F4) the step's crossing was measured from `series.saved`,
      // the optimistic drawn untick (not done): "not done -> not done", no
      // count, and habits_points stayed at the stale 10 while the row holds 3.
      expect(pointsSet(), [0],
          reason: 'LC-1 (un-tick): step 3 saved h1 not done after its last '
              'save (done), so habits_points must be SET with h1 not done '
              '(0 of 2: 0); measured from the optimistic drawn untick the '
              'step "does not cross" and the stale 10 stands');
      expect(awardsBy(memberA), isEmpty,
          reason: 'LC-1 (un-tick): a step to not done awards nothing');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'LC-1 (crosses twice): h1\'s tick is out and refused; in one series '
        'behind it step 10 saves and counts, then step 3 saves: SET 10 with '
        'h1 done and habit_complete for h1, then SET 0 with h1 not done',
        (t) async {
      refuse({
        h1: {1},
      });
      final tickHeld = holdNth(writeOf(h1), 1);
      // Step 10's count, held so that step 3 is set while it is out (step 3
      // then waits in the same series, behind step 10).
      final countHeld = holdNth(scoreWriteA, 1);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: nothing stored for h1, drawn not done');
      expect(drawnOf(t, h2).isCompletedToday, isFalse,
          reason: 'premise: h2 not done');

      // 1. h1's tick (write 1) is out, held.
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's tick is out");
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: the tick is drawn done (optimistic)');

      // 2. Step 10 waits behind the tick.
      final ten = said(notifier(t).updateValue(h1, 10));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9],
          reason: 'premise: the series waits behind the tick');

      // 3. The tick is refused; step 10 is sent and saves; its count (if
      //    any) is held. On base no count is taken: step 10 answers.
      final toggleFailures = reportedFrom('toggleComplete');
      final valueFailures = reportedFrom('updateValue');
      tickHeld.complete();
      await pumpUntil(
          t, () => sentOf(scoreWriteA).isNotEmpty || ten() != null,
          what: "step 10's count is out (or step 10 answered)");
      await settleReal(t, rounds: 4);
      final tickSent = sentOf(writeOf(h1)).first;
      expect(tickSent.json['completed'], isTrue,
          reason: 'premise: the tick was sent as done');
      expect(server.failing(tickSent), isTrue,
          reason: 'premise: the tick was refused by the server');
      expect(tick(), isTrue,
          reason: 'premise: the refused tick is followed: nothing said');
      expect(reportedFrom('toggleComplete'), greaterThan(toggleFailures),
          reason: "premise: the tick's refusal is reported");
      expect(written(writeOf(h1)), [9, 10],
          reason: 'premise: tick then step 10');
      final tenSent = sentOf(writeOf(h1)).last;
      expect(server.failing(tenSent), isFalse,
          reason: 'premise: step 10 was not refused');
      expect(tenSent.json['completed'], isTrue,
          reason: 'premise: step 10 was sent done ...');
      expect(tenSent.json['value'], 10, reason: '... at 10');
      expect(awardsBy(memberA), isEmpty,
          reason: 'premise: nothing awarded while the count is held');
      final threeWhileTenOut = ten() == null;

      // 4. Step 3 is set while step 10's count is out.
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 4);
      expect(drawnOf(t, h1).currentValue, 3, reason: 'premise: drawn 3');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: drawn not done (3 of 9)');

      // 5. Step 10's count is answered; step 3 is sent and saves.
      countHeld.complete();
      await pumpUntil(t, () => three() != null, what: 'step 3 answers');
      await settleReal(t, rounds: 10);
      expect(ten(), isTrue, reason: 'premise: step 10 saved (confirmed)');
      expect(three(), isTrue, reason: 'premise: step 3 saved (confirmed)');
      expect(written(writeOf(h1)), [9, 10, 3],
          reason: 'premise: tick, step 10, step 3, nothing else of h1');
      final threeSent = sentOf(writeOf(h1)).last;
      expect(server.failing(threeSent), isFalse,
          reason: 'premise: step 3 was not refused');
      expect(threeSent.json['completed'], isFalse,
          reason: 'premise: the final (saved) row is not done ...');
      expect(threeSent.json['value'], 3, reason: '... at 3');
      expect(reportedFrom('updateValue'), valueFailures,
          reason: 'premise: no value step reported a failure');
      expect(drawnOf(t, h2).isCompletedToday, isFalse,
          reason: 'premise: h2 untouched');
      expect(written(writeOf(h2)), isEmpty,
          reason: 'premise: nothing of h2 is written');

      // EXPECTED (M18 · CH-1): step 10 crossed up from the last save (h1 as
      // drawn before the run: not done), step 3 crossed down from the last
      // save (step 10: done). In that order: SET 10 (1 of 2), the tick's
      // habit_complete for h1, then SET 0 (0 of 2). On base (c953e46 + F4)
      // step 10 was measured from the optimistic drawn tick (done) and took
      // no count; only step 3's SET 0 was sent and habit_complete was lost.
      expect(
          scoring(),
          ['habits_points=10', 'habit_complete:$h1', 'habits_points=0'],
          reason: 'LC-1 (crosses twice): each step that moved h1 across its '
              'target from what last SAVED counts the day, in order: up '
              '(SET 10 + habit_complete) then down (SET 0)');
      expect(pointsSet(), [10, 0],
          reason: 'LC-1 (crosses twice): SET 10 with h1 done, then SET 0');
      expect(awardsBy(memberA), ['habit_complete:$h1'],
          reason: "LC-1 (crosses twice): step 10 earns the tick's "
              'habit_complete; step 3 (down) earns nothing; no habits_all');
      // Shape check, after the EXPECTED (on base step 10 counts nothing and
      // answers at once): step 3 was set while step 10's count was out, so
      // both steps ran in one series.
      expect(threeWhileTenOut, isTrue,
          reason: "premise: step 3 was set while step 10's count was out");

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "CONTROL: h1's tick saves and counts; a series step 10 waits behind "
        'it and saves: exactly one SET (10) and one habit_complete for h1 '
        '(no double count)', (t) async {
      final tickHeld = holdNth(writeOf(h1), 1);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: nothing stored for h1, drawn not done');
      expect(drawnOf(t, h2).isCompletedToday, isFalse,
          reason: 'premise: h2 not done');

      // 1. h1's tick (write 1) is out, held.
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's tick is out");

      // 2. Step 10 waits behind the tick.
      final ten = said(notifier(t).updateValue(h1, 10));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9],
          reason: 'premise: the series waits behind the tick');

      // 3. The tick saves (and counts); step 10 is sent and saves.
      final toggleFailures = reportedFrom('toggleComplete');
      final valueFailures = reportedFrom('updateValue');
      tickHeld.complete();
      await pumpUntil(t, () => tick() != null && ten() != null,
          what: 'the tick and step 10 answer');
      await settleReal(t, rounds: 10);
      final tickSent = sentOf(writeOf(h1)).first;
      expect(tickSent.json['completed'], isTrue,
          reason: 'premise: the tick was sent as done');
      expect(server.failing(tickSent), isFalse,
          reason: 'premise: the tick was not refused');
      expect(tick(), isTrue, reason: 'premise: the tick saved (confirmed)');
      expect(reportedFrom('toggleComplete'), toggleFailures,
          reason: 'premise: the tick reported no failure');
      expect(ten(), isTrue, reason: 'premise: step 10 saved (confirmed)');
      expect(written(writeOf(h1)), [9, 10],
          reason: 'premise: tick then step 10, nothing else of h1');
      final tenSent = sentOf(writeOf(h1)).last;
      expect(server.failing(tenSent), isFalse,
          reason: 'premise: step 10 was not refused');
      expect(tenSent.json['completed'], isTrue,
          reason: 'premise: the final (saved) row is done ...');
      expect(tenSent.json['value'], 10, reason: '... at 10');
      expect(reportedFrom('updateValue'), valueFailures,
          reason: 'premise: step 10 reported no failure');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: h1 drawn done');
      expect(written(writeOf(h2)), isEmpty,
          reason: 'premise: nothing of h2 is written');

      // EXPECTED: the saved tick counted the day (h1 done: 10) and awarded
      // habit_complete; step 10 is measured from the tick's save (done), so
      // it does not cross and counts nothing more. Base and LC-1 agree.
      expect(scoring(), ['habits_points=10', 'habit_complete:$h1'],
          reason: 'CONTROL: one count and one habit_complete, from the saved '
              'tick; step 10 behind it does not count again');
      expect(pointsSet(), [10], reason: 'CONTROL: exactly one SET (10)');
      expect(awardsBy(memberA), ['habit_complete:$h1'],
          reason: 'CONTROL: exactly one habit_complete for h1');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}
