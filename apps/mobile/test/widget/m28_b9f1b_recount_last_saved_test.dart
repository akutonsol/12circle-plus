import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/notifications/notification_watcher.dart'
    show refreshForNotification;
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 28 · B9-F1b (REVIEW_B9_F1 R1, P3, residual of M27 B9-F1).
//
// When the newest write of a habit fails after the day was counted from a
// list that drew it, the day is counted again (`_recount`) with the habit
// forced to the state the mark holds: what the write that took the count had
// saved. M28 B9-F1 drops that recount once a NEWER write of the habit has
// counted. A newer write that saves WITHOUT a count (a value that does not
// cross the target as the list it was set on drew the habit: a list replaced
// by `habits_assigned` whose reread failed draws a stale state) took no
// count, so the recount was still sent with the mark's older state: the row
// stored one thing and habits_points said the other.
//
// The invariant pinned here: the recount never puts in a habit state older
// than the newest write of that habit that saved (by write order), whether
// that write saved before or after the failed write's recount began to wait.
// A write that failed saved nothing; another habit's or another member's
// write is not this habit's.
//
// One habit, target 9: 20 = done, 0 = not done (two habits: 10 each).
//
// THE = reproduces R1 (fails on the B9-F1 habit_provider.dart).
// CONTROL = passes before and after the fix.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m28_b9f1_recount_ordering_test.dart. The fake stores no write: a read
// draws what `tables` holds. "Reads fail" refuses every GET of habit_logs
// (the replaced list's reread keeps the list it drew).
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission28/implementations/b9_f1b/before/.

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
  // The member's writes, recounts and saved states are kept across lists and
  // generations: each test has its own habit ids.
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
    h1 = 'h1-m28b-${++tests}';
    h2 = 'h2-m28b-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA)];
  });
  tearDown(resetFailureSink);

  bool habitWrite(Sent s, String id) =>
      s.table == 'habit_logs' && s.method == 'POST' && s.json['habit_id'] == id;
  bool h1Write(Sent s) => habitWrite(s, h1);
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

  /// Once true, every read of habit_logs is refused.
  var readsFail = false;

  /// Writes of h1 (any member's) numbered [h1Writes] are refused, and so is
  /// every read of habit_logs once [readsFail].
  void refuse({Set<int> h1Writes = const {}}) {
    readsFail = false;
    server.failing = (s) =>
        (h1Write(s) && h1Writes.contains(numberOf(s, h1Write))) ||
        (readsFail && s.table == 'habit_logs' && s.method == 'GET');
  }

  /// What the server holds for A's h1 from now on.
  void stored(int value) => server.tables['habit_logs'] = [
        {
          'habit_id': h1,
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
  Habit drawn(WidgetTester t) => drawnOf(t, h1);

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

  /// The list L1 is drawn (done when [startDone]). A double tap: T0 (h1
  /// write 1) is out, held; T1 (write 2, back to the start) waits for it.
  /// `habits_assigned` replaces L1 by L2, which reads while T0 is out: it
  /// draws the start, which T0 makes stale. From then on reads fail. Returns
  /// T0's hold and T1's answer.
  Future<(Completer<void>, bool? Function())> doubleTapThenReplaced(
      WidgetTester t,
      {required bool startDone}) async {
    if (startDone) stored(9);
    await mount(t);
    expect(drawn(t).isCompletedToday, startDone, reason: 'premise');
    final t0 = holdNth(h1Write, 1);
    unawaited(notifier(t).toggleComplete(h1));
    await pumpUntil(t, () => written(h1Write).length == 1, what: 'T0 is out');
    final t1 = said(notifier(t).toggleComplete(h1));
    await settleReal(t, rounds: 4);
    expect(written(h1Write), [startDone ? 0 : 9],
        reason: 'premise: T1 waits for T0 (B4b)');
    refreshForNotification('habits_assigned', live(t).invalidate);
    await settleReal(t, rounds: 10);
    expect(drawn(t).isCompletedToday, startDone,
        reason: 'premise: L2 read while T0 was out (stale once it lands)');
    readsFail = true;
    return (t0, t1);
  }

  /// REVIEW_B9_F1 R1 steps 1-5, from [doubleTapThenReplaced]. T0 lands: L1
  /// is replaced, so the day is counted from L2 (which draws the start):
  /// count0, held (A's score write 1). L2's reread fails. T1 fails (the
  /// caller's [refuse] refuses h1 write 2); L1 is gone, nothing is put back;
  /// T1's recount waits for count0, the habit forced to T0's state.
  Future<Completer<void>> t1FailsOnReplacedList(WidgetTester t,
      {required bool startDone}) async {
    final count0 = holdNth(scoreWriteA, 1);
    final (t0, t1) = await doubleTapThenReplaced(t, startDone: startDone);
    t0.complete();
    await pumpUntil(t, () => t1() != null && pointsSet().length == 1,
        what: 'T1 fails, count0 is out');
    await settleReal(t, rounds: 10);
    expect(t1(), isFalse, reason: 'premise: T1, the newest, failed');
    expect(written(h1Write), startDone ? [0, 9] : [9, 0]);
    expect(pointsSet(), [startDone ? 20 : 0],
        reason: 'premise: count0, from L2 (the stale start), is out, held');
    expect(drawn(t).isCompletedToday, startDone,
        reason: "premise: L2's reread failed: it still draws the start");
    return count0;
  }

  group('M28 · B9-F1b: the recount puts in the newest saved state', () {
    testWidgets(
        'THE (REVIEW_B9_F1 R1): T1 fails on a replaced list, its recount '
        'waits; on L2 (stale not done) a value 3 saves without a count; '
        "count0 answers: the recount counts the 3 (not done), not T0's done",
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsOnReplacedList(t, startDone: false);
      final three = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => three() != null, what: 'the value 3');
      await settleReal(t, rounds: 6);
      expect(three(), isTrue, reason: 'premise: 3 saved');
      expect(written(h1Write), [9, 0, 3]);
      expect(pointsSet(), [0],
          reason: 'premise: 3 did not cross L2\'s "not done": no count');
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(drawn(t).currentValue, 3);
      expect(drawn(t).isCompletedToday, isFalse);
      expect(pointsSet(), [0, 0],
          reason: "THE (R1): the recount forced T0's done after 3 (not "
              'done) saved: stored not done, habits_points 20');
      await done(t);
    });

    testWidgets(
        'THE (R1, the other way): L1 drawn done, T0 (not done) and T1 '
        "(done); T1's recount waits; on L2 (stale done) a value 12 saves "
        "without a count: the recount counts the 12 (done), not T0's not done",
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsOnReplacedList(t, startDone: true);
      final twelve = said(notifier(t).updateValue(h1, 12));
      await pumpUntil(t, () => twelve() != null, what: 'the value 12');
      await settleReal(t, rounds: 6);
      expect(twelve(), isTrue, reason: 'premise: 12 saved');
      expect(written(h1Write), [0, 9, 12]);
      expect(pointsSet(), [20],
          reason: 'premise: 12 did not cross L2\'s "done": no count');
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(drawn(t).currentValue, 12);
      expect(pointsSet(), [20, 20],
          reason: "THE (R1): the recount forced T0's not done after 12 "
              '(done) saved: stored done, habits_points 0');
      await done(t);
    });

    testWidgets(
        'THE (the newer value saved BEFORE the failed write\'s recount '
        'began): T0 (done) is out; on L2 (stale not done) a value 3, then a '
        'tick F (done), wait behind it; T0 counts (from L2, drawing F); 3 '
        "saves without a count; F fails: its recount counts the 3, not T0's "
        'done', (t) async {
      refuse(h1Writes: {3});
      await mount(t);
      final t0 = holdNth(h1Write, 1);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 1, what: 'T0 is out');
      refreshForNotification('habits_assigned', live(t).invalidate);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: 'premise: L2 read while T0 was out');
      readsFail = true;
      final three = said(notifier(t).updateValue(h1, 3));
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9], reason: 'premise: 3 and F wait for T0');
      expect(drawn(t).isCompletedToday, isTrue, reason: "premise: L2 draws F");
      t0.complete();
      await pumpUntil(t, () => f() != null, what: 'F fails');
      await settleReal(t, rounds: 6);
      expect(written(h1Write), [9, 3, 9]);
      expect(three(), isTrue, reason: 'premise: 3 saved');
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(drawn(t).currentValue, 3,
          reason: 'premise (B7 F2): put back to what L2 last saved');
      await pumpUntil(t, () => pointsSet().length == 2, what: "F's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet().first, 20,
          reason: "premise: T0's count, from L2 drawing F's done");
      expect(pointsSet(), [20, 0],
          reason: "THE (R1): F's recount forced T0's done after 3 (not "
              'done) saved: stored not done, habits_points 20');
      await done(t);
    });
  });

  group('M28 · B9-F1b controls: only a newer save of this habit counts', () {
    testWidgets(
        'CONTROL (the newer value fails): R1 with the value 3 refused: '
        "nothing newer saved, the recount counts T0's done", (t) async {
      refuse(h1Writes: {2, 3});
      final count0 = await t1FailsOnReplacedList(t, startDone: false);
      final three = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => three() != null, what: 'the value 3 fails');
      await settleReal(t, rounds: 6);
      expect(three(), isFalse, reason: 'premise: 3 failed');
      expect(written(h1Write), [9, 0, 3]);
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 20],
          reason: 'stored: T0 done (T1 and 3 failed): the recount corrects '
              'count0');
      await done(t);
    });

    testWidgets(
        "CONTROL (two habits): h1's recount waits; a value 3 of h2 saves "
        "without a count: h1's recount still counts T0's done for h1",
        (t) async {
      server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
      refuse(h1Writes: {2});
      final count0 = holdNth(scoreWriteA, 1);
      await mount(t);
      final t0 = holdNth(h1Write, 1);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 1, what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      t0.complete();
      await pumpUntil(t, () => t1() != null && pointsSet().length == 1,
          what: 'T1 fails, count0 is out');
      await settleReal(t, rounds: 10);
      expect(t1(), isFalse);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: "premise: put back to T0's done");
      final three = said(notifier(t).updateValue(h2, 3));
      await pumpUntil(t, () => three() != null, what: "h2's value 3");
      await settleReal(t, rounds: 6);
      expect(three(), isTrue);
      expect(drawnOf(t, h2).isCompletedToday, isFalse);
      expect(pointsSet(), [0], reason: "premise: h2's 3 did not count");
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: "h1's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 10],
          reason: "h1 stored done (T0), h2 not done: h2's save is not h1's");
      await done(t);
    });

    testWidgets(
        "CONTROL (two members): A's recount waits; B sets a value 3 of a "
        "habit with the same id (no count); back to A: A's recount counts "
        "T0's done for A", (t) async {
      server.tables['client_habits'] = [habit(h1, memberA), habit(h1, memberB)];
      refuse(h1Writes: {2});
      final count0 = holdNth(scoreWriteA, 1);
      await mount(t);
      final t0 = holdNth(h1Write, 1);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 1, what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      t0.complete();
      await pumpUntil(t, () => t1() != null && pointsSet().length == 1,
          what: 'T1 fails, count0 is out');
      await settleReal(t, rounds: 10);
      expect(t1(), isFalse);
      stored(9); // T0 stored done for A
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isFalse, reason: "premise: B's list");
      final threeB = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => threeB() != null, what: "B's value 3");
      await settleReal(t, rounds: 6);
      expect(threeB(), isTrue);
      expect(written(h1Write), [9, 0, 3]);
      expect(pointsSetBy(memberB), isEmpty, reason: "premise: B's 3: no count");
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: "A's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: "A's h1 stored done (T0): B's save is not A's");
      expect(pointsSetBy(memberB), isEmpty);
      await done(t);
    });
  });
}
