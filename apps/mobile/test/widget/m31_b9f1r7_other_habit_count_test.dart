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

// Mission 31 · B9F1-R7 (REVIEW_B9_F1 §R7, P3, client-only).
//
// The day's habits_points are SET from the list as it is drawn. When ANOTHER
// habit's save counts the day while a write of habit H is out or waiting, the
// count draws H as that write would leave it. Only the counting habit's own
// newest write was marked for a recount (M27 B9), so if H's write then failed
// and H was put back, nothing counted the day again: the day stayed counted
// from H's unsaved state (trace: H stored done, the day SET 10 of 20).
//
// The invariant pinned here: every habit that a count drew with a write out
// or waiting has that newest write marked; if it fails, the day is counted
// again after that count (and after any count it was already marked by), from
// the list now drawn with H as it last saved. H's own count chains onto that
// mark too (M32 · F4, m32_f4_own_count_chains_test.dart): on c953e46 it
// replaced it, so the recount waited for H's own count only. A count of
// another habit still never stands in for H's own waiting recount (M28 ·
// B9-F1, T:453).
//
// Habits have target 9. Two habits: 0 / 10 / 20; three: 0 / 7 / 13 / 20.
//
// THE = fails on the pre-change habit_provider.dart (4811cd2 + WS-C).
// CONTROL = passes before and after the change.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m28_b9f1_recount_ordering_test.dart. habit_logs is empty unless a test
// stores rows: a read draws "not done".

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
  // The member's queue of writes (and of recounts) is kept across lists and
  // generations: each test has its own habit ids.
  var tests = 0;
  var h1 = 'h1';
  var h2 = 'h2';
  var h3 = 'h3';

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
    h1 = 'h1-m31r7-${++tests}';
    h2 = 'h2-m31r7-$tests';
    h3 = 'h3-m31r7-$tests';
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
  bool scoreWriteBy(Sent s, String who) =>
      s.table == 'daily_scores' && s.isWrite && s.who == who;
  bool scoreWriteA(Sent s) => scoreWriteBy(s, memberA);

  /// [s]'s place (from 1) among the requests of its [kind], in the order sent.
  int numberOf(Sent s, bool Function(Sent) kind) =>
      server.log.where(kind).toList().indexOf(s) + 1;

  List<Object?> written(bool Function(Sent) kind) =>
      [for (final s in server.log.where(kind)) s.json['value']];

  /// The day's habits_points [who]'s writes set, in the order sent.
  List<Object?> pointsSetBy(String who) => [
        for (final s in server.log)
          if (scoreWriteBy(s, who))
            switch (jsonDecode(s.body)) {
              final List<Object?> l => (l.first as Map)['habits_points'],
              final Map<String, Object?> m => m['habits_points'],
              _ => null,
            },
      ];
  List<Object?> pointsSet() => pointsSetBy(memberA);

  /// A's writes of each habit id numbered as given (from 1, per habit, in
  /// the order sent), and A's score writes numbered [scoreWrites], are
  /// refused.
  void refuse(Map<String, Set<int>> writes, {Set<int> scoreWrites = const {}}) {
    server.failing = (s) {
      for (final MapEntry(key: id, value: numbers) in writes.entries) {
        final kind = writeOf(id);
        if (kind(s) && numbers.contains(numberOf(s, kind))) return true;
      }
      return scoreWriteA(s) && scoreWrites.contains(numberOf(s, scoreWriteA));
    };
  }

  /// What the server holds for A's habits from now on: value by habit id.
  void stored(Map<String, int> values) => server.tables['habit_logs'] = [
        for (final MapEntry(key: id, value: value) in values.entries)
          {
            'habit_id': id,
            'user_id': memberA,
            'logged_date': DateTime.now().toIso8601String().split('T')[0],
            'value': value,
            'completed': value >= 9,
          }
      ];

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  /// Holds the request numbered [n] of its [kind] (it is logged as sent).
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

  /// What [answer] has answered so far (null: nothing yet).
  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  /// [id] is ticked; the tick saves and is answered.
  Future<void> tickSaves(WidgetTester t, String id) async {
    final tick = said(notifier(t).toggleComplete(id));
    await pumpUntil(t, () => tick() != null, what: 'the $id tick');
    await settleReal(t, rounds: 6);
    expect(tick(), isTrue, reason: 'premise: the $id tick saved');
  }

  group("M31 · B9F1-R7: another habit's count marks a habit that is out", () {
    testWidgets(
        "THE #1 (REVIEW_B9_F1 R7 trace, ticks): h1 stored done; h1's tick is "
        'out, held, refused; h2 is ticked, saves and counts; h1 fails: the day '
        'is counted again (h1 done, h2 done)', (t) async {
      stored({h1: 9});
      refuse({h1: {1}});
      final h1Held = holdNth(writeOf(h1), 1);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isTrue, reason: 'premise');
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's tick is out");
      await tickSaves(t, h2);
      expect(written(writeOf(h2)), [9],
          reason: "premise: h2 is not held behind h1's write");
      expect(pointsSet(), [10],
          reason: "premise: h2 counted from the list drawing h1's tick");
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's tick fails");
      await settleReal(t, rounds: 10);
      expect(tick1(), isFalse, reason: 'premise: the failure is said');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: h1 put back to done');
      expect(pointsSet(), [10, 20],
          reason: "THE (R7): h1's failure was not counted again: both stored "
              'done, the day stays 10');
      await done(t);
    });

    testWidgets(
        "THE #2 (slider): h1 drawn 9 (done); h1's value 3 is out, held, "
        'refused; h2 counts; the value fails: the day is counted again',
        (t) async {
      stored({h1: 9});
      refuse({h1: {1}});
      final h1Held = holdNth(writeOf(h1), 1);
      await mount(t);
      expect(drawnOf(t, h1).currentValue, 9, reason: 'premise');
      final three = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'the value 3 is out');
      await tickSaves(t, h2);
      expect(pointsSet(), [10],
          reason: 'premise: h2 counted from the list drawing h1 at 3');
      h1Held.complete();
      await pumpUntil(t, () => three() != null, what: 'the value 3 fails');
      await settleReal(t, rounds: 10);
      expect(three(), isFalse, reason: 'premise: the failure is said');
      expect(drawnOf(t, h1).currentValue, 9, reason: 'premise: put back to 9');
      expect(pointsSet(), [10, 20],
          reason: "THE (R7): the failed value's state stayed counted");
      await done(t);
    });

    testWidgets(
        "THE #3 (a recount draws another habit's out write): h1 out, refused; "
        "h2's tick saves and counts; h2's untick is out, held, refused; h1 "
        "fails and is counted again (drawing h2's untick); h2's untick fails: "
        'counted again', (t) async {
      stored({h1: 9});
      refuse({
        h1: {1},
        h2: {2},
      });
      final h1Held = holdNth(writeOf(h1), 1);
      await mount(t);
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's tick is out");
      await tickSaves(t, h2);
      expect(pointsSet(), [10], reason: 'premise: h1 drawn not done, h2 done');
      final h2Held = holdNth(writeOf(h2), 2);
      final untick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => written(writeOf(h2)).length == 2,
          what: "h2's untick is out");
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's tick fails");
      await settleReal(t, rounds: 10);
      expect(tick1(), isFalse);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: h1 put back to done');
      expect(pointsSet(), [10, 10],
          reason: "THE (R7): h1's failure is counted again, drawing h2's "
              'untick that is still out (h1 done, h2 not done)');
      h2Held.complete();
      await pumpUntil(t, () => untick2() != null, what: "h2's untick fails");
      await settleReal(t, rounds: 10);
      expect(untick2(), isFalse);
      expect(drawnOf(t, h2).isCompletedToday, isTrue,
          reason: 'premise: h2 put back to done');
      expect(pointsSet(), [10, 10, 20],
          reason: "THE (R7 sibling): the recount drew h2's untick; its "
              'failure was not counted again');
      await done(t);
    });

    testWidgets(
        "THE #4 (ordering): h1's T0 saves and countH answers; T1 is out, "
        "refused; h2 counts, its count held; T1 fails: the recount waits for "
        "h2's count", (t) async {
      refuse({h1: {2}});
      final t0Held = holdNth(writeOf(h1), 1);
      final t1Held = holdNth(writeOf(h1), 2);
      final countH2 = holdNth(scoreWriteA, 2);
      await mount(t);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9], reason: 'premise: T1 waits for T0');
      t0Held.complete();
      await pumpUntil(t, () => written(writeOf(h1)).length == 2,
          what: 'T1 is out');
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [0],
          reason: 'premise: countH from the list drawing T1 (answered)');
      // h2's tick answers only once its count is answered: wait for the
      // count to be sent instead.
      unawaited(notifier(t).toggleComplete(h2));
      await pumpUntil(
          t, () => written(writeOf(h2)).length == 1 && pointsSet().length == 2,
          what: "h2 saves, its count is out");
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [0, 10],
          reason: "premise: h2's count (drawing T1), held");
      t1Held.complete();
      await pumpUntil(t, () => t1() != null, what: 'T1 fails');
      await settleReal(t, rounds: 10);
      expect(t1(), isFalse);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: "premise: put back to T0's done");
      expect(pointsSet(), [0, 10],
          reason: "THE (R7, ordering): T1's recount was sent before h2's "
              'count, which drew T1, was answered');
      countH2.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 10, 20],
          reason: 'after both counts: h1 done (T0), h2 done');
      await done(t);
    });

    testWidgets(
        "CONTROL #5 (the chain keeps H's own wait): as #4, but countH is held "
        "and h2's count is not: the recount waits for countH", (t) async {
      refuse({h1: {2}});
      final t0Held = holdNth(writeOf(h1), 1);
      final t1Held = holdNth(writeOf(h1), 2);
      final countH = holdNth(scoreWriteA, 1);
      await mount(t);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      t0Held.complete();
      await pumpUntil(
          t, () => written(writeOf(h1)).length == 2 && pointsSet().length == 1,
          what: 'T1 is out, countH is out');
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [0], reason: 'premise: countH (drawing T1), held');
      await tickSaves(t, h2);
      expect(pointsSet(), [0, 10],
          reason: "premise: h2's count (drawing T1), answered");
      t1Held.complete();
      await pumpUntil(t, () => t1() != null, what: 'T1 fails');
      await settleReal(t, rounds: 10);
      expect(t1(), isFalse);
      expect(pointsSet(), [0, 10],
          reason: 'the recount waits for countH, which drew T1');
      countH.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 10, 20]);
      await done(t);
    });

    testWidgets(
        "CONTROL #6 (H saves after h2's count): no recount; h1 counts itself",
        (t) async {
      stored({h1: 9});
      final h1Held = holdNth(writeOf(h1), 1);
      await mount(t);
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's tick is out");
      await tickSaves(t, h2);
      expect(pointsSet(), [10], reason: 'premise');
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's tick saves");
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue);
      expect(drawnOf(t, h1).isCompletedToday, isFalse);
      expect(pointsSet(), [10, 10],
          reason: "h1's own count; nothing counts again");
      await done(t);
    });

    testWidgets(
        'CONTROL #7 (H fails, no count taken): a lone failure is not scored',
        (t) async {
      stored({h1: 9});
      refuse({h1: {1}});
      final h1Held = holdNth(writeOf(h1), 1);
      await mount(t);
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "h1's tick is out");
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's tick fails");
      await settleReal(t, rounds: 14);
      expect(tick1(), isFalse);
      expect(drawnOf(t, h1).isCompletedToday, isTrue);
      expect(pointsSet(), isEmpty);
      await done(t);
    });

    testWidgets(
        'THE #8 (three habits): h1 and h3 stored done, both unticked, held, '
        'refused; h2 counts; h3 fails first, then h1: each is counted again',
        (t) async {
      server.tables['client_habits'] = [
        habit(h1, memberA),
        habit(h2, memberA),
        habit(h3, memberA),
      ];
      stored({h1: 9, h3: 9});
      refuse({
        h1: {1},
        h3: {1},
      });
      final h1Held = holdNth(writeOf(h1), 1);
      final h3Held = holdNth(writeOf(h3), 1);
      await mount(t);
      final tick1 = said(notifier(t).toggleComplete(h1));
      final tick3 = said(notifier(t).toggleComplete(h3));
      await pumpUntil(
          t,
          () =>
              written(writeOf(h1)).length == 1 &&
              written(writeOf(h3)).length == 1,
          what: 'h1 and h3 are out');
      await tickSaves(t, h2);
      expect(pointsSet(), [7], reason: 'premise: only h2 drawn done');
      h3Held.complete();
      await pumpUntil(t, () => tick3() != null, what: "h3's untick fails");
      await settleReal(t, rounds: 10);
      expect(tick3(), isFalse);
      expect(pointsSet(), [7, 13],
          reason: "THE (R7): h3's failure counted again (h1 still drawn not "
              'done, h2 done, h3 done)');
      h1Held.complete();
      await pumpUntil(t, () => tick1() != null, what: "h1's untick fails");
      await settleReal(t, rounds: 10);
      expect(tick1(), isFalse);
      expect(pointsSet(), [7, 13, 20],
          reason: "THE (R7): h1's failure counted again (all done)");
      await done(t);
    });

    testWidgets(
        "CONTROL #9 (two members): A's h1 tick is out, refused; B's h2 saves "
        "and counts for B; back to A, A's tick fails: nothing for A, B's "
        'count stays B\'s', (t) async {
      server.tables['client_habits'] = [
        habit(h1, memberA),
        habit(h1, memberB),
        habit(h2, memberB),
      ];
      refuse({h1: {1}});
      final h1Held = holdNth(writeOf(h1), 1);
      await mount(t);
      final tickA = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "A's h1 tick is out");
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      await tickSaves(t, h2);
      expect(pointsSetBy(memberB), [10],
          reason: "premise: B's count (B's h1 not done, h2 done)");
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      h1Held.complete();
      await pumpUntil(t, () => tickA() != null, what: "A's tick fails");
      await settleReal(t, rounds: 14);
      expect(tickA(), isFalse);
      expect(pointsSetBy(memberA), isEmpty,
          reason: "B's count is not a count of A's day");
      expect(pointsSetBy(memberB), [10], reason: 'nothing more for B');
      await done(t);
    });

    // QA_R1 finding 1 (mutant T6: `_markOthers` also calls `_countedBy` for
    // the habit it marks). A variant of m28_b9f1_recount_ordering_test.dart
    // CONTROL (two habits), T:453, with count0 answered while T2 is still
    // held: R1 (T1's recount, waiting for count0) must then be sent at once,
    // before T2 is over. In T:453 count0 answers after T2 has failed, and
    // T2's own R7 recount supplies the third SET of 20, so dropping R1 went
    // unseen.
    //
    // Trace on the current code: T0 saves, count0 (SET 0) is held; T1 fails,
    // R1 waits for count0 (h1's _Recounts: waiting 1, counted 0). T2 (not
    // done) is out, held. h2's tick saves and counts (SET 10); _markOthers
    // marks T2 and does not touch h1's _Recounts. count0 answers: R1 checks
    // `counted (0) > T1.serial`: false, so it is sent: h1 as T0 saved it
    // (done), h2 done: SET 20, while T2 is still out.
    // Under T6: h2's count ran `_countedBy(h1, T2.serial)`, so counted =
    // T2.serial > T1.serial and R1 returns: the day stays [0, 10].
    // M32 · F4 (M31 review Q-F5): THE, not CONTROL: it also fails on the
    // pre-change provider (mut2_T00_revert_to_wsc: with no mark from h2's
    // count, T2's failure is not counted again, so the last expect gets no
    // fourth SET). Its body and reasons are unchanged.
    testWidgets(
        "THE #10 (QA_R1 F1, T:453 variant): h1's recount R1 waits for "
        "count0; T2 of h1 is out, held; h2 counts; count0 answers while T2 is "
        "still out: R1 is sent (another habit's count is not a count of h1)",
        (t) async {
      refuse({h1: {2, 3}});
      final count0 = holdNth(scoreWriteA, 1);
      await mount(t);
      // m28 t1FailsWhileCount0IsOut, with two habits.
      final t0Held = holdNth(writeOf(h1), 1);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9], reason: 'premise: T1 waits for T0');
      t0Held.complete();
      await pumpUntil(t, () => t1() != null && pointsSet().length == 1,
          what: 'T1 fails, count0 is out');
      await settleReal(t, rounds: 10);
      expect(t1(), isFalse, reason: 'premise: T1 failed: said');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: "premise: put back to T0's done");
      expect(pointsSet(), [0],
          reason: 'premise: count0 (drawing T1, h2 not done) is out, held');
      // T2 of h1 (not done, write 3) is out, held, and will fail.
      final t2Held = holdNth(writeOf(h1), 3);
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 3,
          what: 'T2 out');
      await tickSaves(t, h2);
      expect(written(writeOf(h2)), [9],
          reason: "premise: h2's write is not held behind h1's recount");
      expect(pointsSet(), [0, 10],
          reason: 'premise: h2 counted from the list drawing T2 (h1 not done)');
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(t2(), isNull, reason: 'premise: T2 is still out');
      expect(pointsSet(), [0, 10, 20],
          reason: "CONTROL (T6): R1 is sent once count0 answers (h1 as T0 "
              "saved it, done; h2 done): h2's count did not stand in for it");
      t2Held.complete();
      await pumpUntil(t, () => t2() != null, what: 'T2 fails');
      await settleReal(t, rounds: 10);
      expect(t2(), isFalse);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: "premise: put back to T0's done");
      expect(pointsSet(), [0, 10, 20, 20],
          reason: "T2's own R7 recount (h2's count drew T2): h1 done, h2 done");
      await done(t);
    });

    // QA_R1 finding 2 (mutant T12: `_bothAnswered` without `onError`). As #5,
    // but countH (H's own score write, score write 1) is REFUSED, and T1 then
    // SAVES: T1's mark, chained as _bothAnswered(countH, h2's count), is
    // dropped and never awaited.
    //
    // Trace on the current code: T0 saves; countH (SET 0, drawing T1) is out,
    // held; T0's own mark on T1: after = countH. h2's tick saves and counts
    // (SET 10, answered); _markOthers chains T1's mark: after =
    // _bothAnswered(countH, h2's count). countH is released and refused: T0's
    // _scoreSaved catches it (reported as '...toggleComplete.points', not
    // thrown); Future.wait errors, and the `onError` in _bothAnswered turns
    // it into a value, so the chained future completes normally with nobody
    // listening. T1 saves and counts itself (h1 not done, h2 done: SET 10).
    // No uncaught error: t.takeException() is null.
    // Under T12: `.then((_) {})` has no error handler, so the chained future
    // completes with countH's error while nothing listens (T1 is still out;
    // after T1 saves, nothing ever will). The Dart runtime reports that as an
    // uncaught async error to the future's zone. That zone is the test's:
    // _markOthers runs in the continuation of h2's toggleComplete, called
    // from the test body (testWidgets' fake-async zone; tester.runAsync's
    // real-time zone is forked from it and forwards errors to it). The
    // binding's zone handler records an uncaught zone error as the test's
    // exception, so the test fails (takeException not null, or "Test failed"
    // when it ends). That is reasoned from flutter_test's zone set-up; it is
    // only confirmed when the lead runs T12 against this test.
    testWidgets(
        "CONTROL #11 (QA_R1 F2): as #5, but countH is refused and T1 then "
        "saves: the chained mark is dropped, never awaited, and raises no "
        'uncaught error', (t) async {
      refuse(const {}, scoreWrites: {1});
      final t0Held = holdNth(writeOf(h1), 1);
      final t1Held = holdNth(writeOf(h1), 2);
      final countH = holdNth(scoreWriteA, 1);
      await mount(t);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      t0Held.complete();
      await pumpUntil(
          t, () => written(writeOf(h1)).length == 2 && pointsSet().length == 1,
          what: 'T1 is out, countH is out');
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [0], reason: 'premise: countH (drawing T1), held');
      await tickSaves(t, h2);
      expect(pointsSet(), [0, 10],
          reason: "premise: h2's count (drawing T1), answered");
      final before = reported.length;
      countH.complete();
      await settleReal(t, rounds: 10);
      expect(reported.length, greaterThan(before),
          reason: "premise: countH's refusal is reported (best effort)");
      expect(t.takeException(), isNull,
          reason: 'the chained mark (countH failed) is no uncaught error');
      t1Held.complete();
      await pumpUntil(t, () => t1() != null, what: 'T1 saves');
      await settleReal(t, rounds: 10);
      expect(t1(), isTrue, reason: 'premise: T1 saved: its mark is dropped');
      expect(drawnOf(t, h1).isCompletedToday, isFalse);
      expect(pointsSet(), [0, 10, 10],
          reason: "T1's own count (h1 not done, h2 done); no recount");
      await done(t);
    });
  });
}
