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

// Mission 28 · B9-F1 (REVIEW_B9, P3, introduced by M27 B9).
//
// When the newest write of a habit fails after the day's habits_points were
// counted from a list that drew it (REVIEW_B7 F1), M27 B9 counts the day
// again once that count is answered (`_recount`), with the habit as it last
// saved. That recount was not ordered against a NEWER write of the habit
// queued after the failure: if the newer write saved and counted before the
// earlier count was answered, the recount was sent after it and SET the day
// from the stale "what last saved" (REVIEW_B9 trace: stored not done,
// habits_points 20).
//
// The invariant pinned here: an older recount is never sent after a count
// taken by a newer write of the same member's same habit (or by a newer
// recount). Only a COUNT stands in for the recount: a newer write that fails,
// or saves without crossing the target (no count), or is still out when the
// earlier count is answered, leaves the recount to be sent (B7-F1 stays
// closed). Other habits, other members: independent.
//
// One habit, target 9: 20 = done, 0 = not done (two habits: 10 each).
//
// THE = reproduces B9-F1 (fails on the pre-fix habit_provider.dart).
// CONTROL = passes before and after the fix.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m27_b9_habit_points_after_failed_follower_test.dart. habit_logs is left
// empty unless a test stores a row: a read draws "not done".
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission28/implementations/b9_f1/before/.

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
    h1 = 'h1-m28-${++tests}';
    h2 = 'h2-m28-$tests';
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
  bool h2Write(Sent s) => habitWrite(s, h2);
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

  /// A's writes of h1 numbered [h1Writes], and A's score writes numbered
  /// [scoreWrites] (from 1, in the order sent), are refused.
  void refuse({Set<int> h1Writes = const {}, Set<int> scoreWrites = const {}}) {
    server.failing = (s) =>
        (h1Write(s) && h1Writes.contains(numberOf(s, h1Write))) ||
        (scoreWriteA(s) && scoreWrites.contains(numberOf(s, scoreWriteA)));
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

  /// REVIEW_B9 B9-F1 steps 1-3. The list is drawn; a double tap: T0 (done,
  /// write 1) is out, held; T1 (not done, write 2) waits. T0 lands and the
  /// day is counted from the list drawn, which draws T1: count0 = SET 0, held
  /// (A's score write [count0At]). T1 fails (the caller's [refuse] refuses h1
  /// write 2): the habit is put back done, and T1's recount waits for count0.
  Future<Completer<void>> t1FailsWhileCount0IsOut(WidgetTester t,
      {int count0At = 1}) async {
    final count0 = holdNth(scoreWriteA, count0At);
    await mount(t);
    final t0 = holdNth(h1Write, 1);
    unawaited(notifier(t).toggleComplete(h1));
    await pumpUntil(t, () => written(h1Write).length == 1, what: 'T0 is out');
    final t1 = said(notifier(t).toggleComplete(h1));
    await settleReal(t, rounds: 4);
    expect(written(h1Write), [9], reason: 'premise: T1 waits for T0 (B4b)');
    t0.complete();
    await pumpUntil(t, () => t1() != null && pointsSet().length == 1,
        what: 'T1 fails, count0 is out');
    await settleReal(t, rounds: 10);
    expect(t1(), isFalse, reason: 'premise: T1, the newest, failed: said');
    expect(drawn(t).isCompletedToday, isTrue,
        reason: 'premise (B7 F2): put back to what T0 saved');
    expect(pointsSet(), [0],
        reason: 'premise: count0 (from the list drawing T1) is out, held');
    return count0;
  }

  /// After [t1FailsWhileCount0IsOut]: a second double tap. T2 (not done,
  /// h1 write 3) is out, held; T3 (done, write 4) waits. T2 saves and counts
  /// from the list drawn, which draws T3: count2 = SET 20, held (A's score
  /// write 2). T3 fails (write 4 refused): put back to T2's "not done", and
  /// T3's recount waits for count2.
  Future<Completer<void>> t3FailsWhileCount2IsOut(WidgetTester t) async {
    final count2 = holdNth(scoreWriteA, 2);
    final t2 = holdNth(h1Write, 3);
    unawaited(notifier(t).toggleComplete(h1));
    await pumpUntil(t, () => written(h1Write).length == 3, what: 'T2 is out');
    final t3 = said(notifier(t).toggleComplete(h1));
    await settleReal(t, rounds: 4);
    expect(written(h1Write), [9, 0, 0], reason: 'premise: T3 waits for T2');
    t2.complete();
    await pumpUntil(t, () => t3() != null && pointsSet().length == 2,
        what: 'T3 fails, count2 is out');
    await settleReal(t, rounds: 10);
    expect(written(h1Write), [9, 0, 0, 9]);
    expect(t3(), isFalse, reason: 'premise: T3, the newest, failed');
    expect(drawn(t).isCompletedToday, isFalse,
        reason: "premise: put back to T2's not done");
    expect(pointsSet(), [0, 20],
        reason: 'premise: count2 (from the list drawing T3) is out, held');
    return count2;
  }

  group('M28 · B9-F1: an older recount never overwrites a newer count', () {
    testWidgets(
        'THE (REVIEW_B9 trace, tick): T1 fails while count0 is out, T2 (not '
        'done) saves and counts, then count0 answers: the recount is not sent '
        'after T2 (stored not done, the day stays 0)', (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => t2() != null, what: 'T2');
      await settleReal(t, rounds: 10);
      expect(t2(), isTrue, reason: 'premise: T2 saved');
      expect(written(h1Write), [9, 0, 0]);
      expect(pointsSet(), [0, 0], reason: 'premise: T2 counted not done');
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(drawn(t).isCompletedToday, isFalse);
      expect(pointsSet(), [0, 0],
          reason: "THE (B9-F1): T1's recount, from T0's stale done, was sent "
              "after T2's count: stored not done, habits_points 20");
      await done(t);
    });

    testWidgets(
        'THE (REVIEW_B9 trace, slider): T1 fails while count0 is out, a new '
        'value 3 saves and counts, then count0 answers: the recount is not '
        'sent after it', (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final three = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => three() != null, what: 'the value 3');
      await settleReal(t, rounds: 10);
      expect(three(), isTrue, reason: 'premise: 3 saved');
      expect(written(h1Write), [9, 0, 3]);
      expect(pointsSet(), [0, 0], reason: 'premise: 3 crossed: counted');
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(drawn(t).currentValue, 3);
      expect(pointsSet(), [0, 0],
          reason: 'THE (B9-F1): the stale recount SET 20 after the value 3 '
              'counted (stored 3, not done)');
      await done(t);
    });

    testWidgets(
        'THE (one habit, two recounts, the newer one\'s count answers '
        'first): the newer recount is sent, the older one is not sent after '
        'it', (t) async {
      refuse(h1Writes: {2, 4});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final count2 = await t3FailsWhileCount2IsOut(t);
      count2.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: "T3's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20, 0],
          reason: "premise: T3's recount, from T2's not done");
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(drawn(t).isCompletedToday, isFalse);
      expect(pointsSet(), [0, 20, 0],
          reason: "THE (B9-F1): T1's recount (T0's done) was sent last: "
              'stored not done, habits_points 20');
      await done(t);
    });

    testWidgets(
        'THE (one habit, two recounts, the older one\'s count answers '
        'first): the older recount is not sent once a newer write counted; '
        'the newer recount is', (t) async {
      refuse(h1Writes: {2, 4});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final count2 = await t3FailsWhileCount2IsOut(t);
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 20],
          reason: "THE (B9-F1): T1's recount was sent after T2's count");
      count2.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: "T3's recount");
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 20, 0], reason: "T3's recount, the newest");
      expect(drawn(t).isCompletedToday, isFalse);
      await done(t);
    });

    testWidgets(
        "THE (the older recount's count fails after the newer recount "
        'saved): the older recount is still not sent', (t) async {
      refuse(h1Writes: {2, 4}, scoreWrites: {1});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final count2 = await t3FailsWhileCount2IsOut(t);
      count2.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: "T3's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20, 0], reason: "premise: T3's recount");
      final pointsFailures = reported
          .where((f) => f.origin == 'LiveHabitNotifier.toggleComplete.points')
          .length;
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(
          reported
              .where(
                  (f) => f.origin == 'LiveHabitNotifier.toggleComplete.points')
              .length,
          pointsFailures + 1,
          reason: 'premise: count0 was refused, recorded where it was taken');
      expect(pointsSet(), [0, 20, 0],
          reason: "THE (B9-F1): T1's recount was sent after T3's");
      await done(t);
    });

    testWidgets(
        'THE (A -> B -> A): the old list\'s recount waits, the new list\'s '
        'tick (not done) saves and counts: the recount is not sent after it',
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      stored(9);
      await switchTo(t, memberB);
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: "premise: A's new list read T0's done");
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => t2() != null, what: 'T2');
      await settleReal(t, rounds: 10);
      expect(t2(), isTrue);
      expect(pointsSet(), [0, 0], reason: 'premise: T2 counted not done');
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 0],
          reason: "THE (B9-F1, across generations): the old list's recount "
              'SET 20 after T2 stored not done');
      expect(pointsSetBy(memberB), isEmpty);
      await done(t);
    });

    testWidgets(
        'THE (the list replaced, habits_assigned, before the recount): the '
        'new list\'s tick saves and counts: the old list\'s recount is not '
        'sent after it', (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      stored(9);
      refreshForNotification('habits_assigned', live(t).invalidate);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: "premise: the new list read T0's done");
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => t2() != null, what: 'T2');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 0], reason: 'premise: T2 counted not done');
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 0],
          reason: "THE (B9-F1): the replaced list's recount SET 20 last");
      await done(t);
    });

    testWidgets(
        'THE (repeated writes of the habit): after T1 fails, three more taps '
        'save and count in turn; count0 answers last: no recount follows',
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      for (var i = 0; i < 3; i++) {
        final tap = said(notifier(t).toggleComplete(h1));
        await pumpUntil(t, () => tap() != null, what: 'tap $i');
        await settleReal(t, rounds: 6);
        expect(tap(), isTrue);
      }
      expect(written(h1Write), [9, 0, 0, 9, 0]);
      expect(pointsSet(), [0, 0, 20, 0],
          reason: 'premise: each saved tick counted once');
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(drawn(t).isCompletedToday, isFalse);
      expect(pointsSet(), [0, 0, 20, 0],
          reason: "THE (B9-F1): T1's recount (T0's done) SET 20 last");
      await done(t);
    });

    testWidgets(
        "THE (a newer series counts, then its newest value fails, while T1's "
        "recount waits): the series' own recount is sent, T1's is not",
        (t) async {
      refuse(h1Writes: {2, 4});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final threeHeld = holdNth(h1Write, 3);
      final three = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 3, what: '3 out');
      final twelve = said(notifier(t).updateValue(h1, 12));
      await settleReal(t, rounds: 4);
      threeHeld.complete();
      await pumpUntil(t, () => twelve() != null && pointsSet().length == 3,
          what: "12 fails, the series' recount");
      await settleReal(t, rounds: 10);
      expect(written(h1Write), [9, 0, 3, 12]);
      expect(three(), isTrue);
      expect(twelve(), isFalse, reason: 'premise: the newest value failed');
      expect(drawn(t).currentValue, 3, reason: 'premise: what last saved');
      expect(pointsSet(), [0, 20, 0],
          reason: "3 crossed, counted from the list drawing 12; 12 failed: "
              "the series' own recount (3, not done) is sent");
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 20, 0],
          reason: "THE (B9-F1): T1's recount (T0's done) SET 20 last");
      await done(t);
    });
  });

  group('M28 · B9-F1 controls: the recount still corrects what it must', () {
    testWidgets(
        'CONTROL (two habits): h1\'s recount waits; h2 is ticked, sent at '
        'once, and counted: h1\'s recount is still sent (another habit\'s '
        'count does not stand in for it)', (t) async {
      server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
      refuse(h1Writes: {2, 3});
      final count0 = await t1FailsWhileCount0IsOut(t);
      // T2 of h1 (not done) is out, held, and will fail: the list draws it
      // while h2 is counted.
      final t2Held = holdNth(h1Write, 3);
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 3, what: 'T2 out');
      final tick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => tick2() != null, what: 'the h2 tick');
      await settleReal(t, rounds: 6);
      expect(written(h2Write), [9],
          reason: "h2's write is not held behind h1's recount");
      expect(tick2(), isTrue);
      expect(pointsSet(), [0, 10],
          reason: 'premise: h2 counted from the list drawing T2 (h1 not done)');
      t2Held.complete();
      await pumpUntil(t, () => t2() != null, what: 'T2 fails');
      await settleReal(t, rounds: 6);
      expect(t2(), isFalse);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: put back to T0\'s done');
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: "h1's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 10, 20],
          reason: "h1's recount corrects the day (h1 stored done, h2 done)");
      await done(t);
    });

    testWidgets(
        "CONTROL (two members): A's recount waits; B ticks a habit with the "
        "same id and it is counted for B; back to A: A's recount is sent for "
        'A only', (t) async {
      server.tables['client_habits'] = [habit(h1, memberA), habit(h1, memberB)];
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      final tickB = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => tickB() != null, what: "B's tick");
      await settleReal(t, rounds: 6);
      expect(tickB(), isTrue);
      expect(pointsSetBy(memberB), [20], reason: "premise: B's own count");
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: "A's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: "A's recount corrects A's day (T0 stored done); B's count "
              'is not a newer write of A');
      expect(pointsSetBy(memberB), [20], reason: 'nothing more for B');
      await done(t);
    });

    testWidgets(
        'CONTROL (the newer recount\'s SET fails after the older recount was '
        'sent): recorded, not retried, and the older one is not sent again',
        (t) async {
      refuse(h1Writes: {2, 4}, scoreWrites: {4});
      final count0 = await t1FailsWhileCount0IsOut(t);
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: "T1's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: "T1's recount: no newer write had counted");
      final t2Held = holdNth(h1Write, 3);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 3, what: 'T2 out');
      final t3 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      final before = reported
          .where((f) => f.origin == 'LiveHabitNotifier.toggleComplete.points')
          .length;
      t2Held.complete();
      await pumpUntil(t, () => t3() != null && pointsSet().length == 4,
          what: "T3 fails and T3's recount is sent");
      await settleReal(t, rounds: 14);
      expect(t3(), isFalse);
      expect(pointsSet(), [0, 20, 20, 0],
          reason: "T2's count (drawing T3), then T3's recount (refused)");
      expect(
          reported
              .where(
                  (f) => f.origin == 'LiveHabitNotifier.toggleComplete.points')
              .length,
          before + 1,
          reason: "the refused recount is recorded (no false success)");
      await done(t);
    });

    testWidgets(
        'CONTROL (an older write\'s failure does not erase a newer saved '
        'value): T1 fails while count0 is out, a value 12 saves without '
        'crossing (no count): the recount is still sent, the value stays',
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final twelve = said(notifier(t).updateValue(h1, 12));
      await pumpUntil(t, () => twelve() != null, what: 'the value 12');
      await settleReal(t, rounds: 6);
      expect(twelve(), isTrue);
      expect(pointsSet(), [0], reason: 'premise: 9 -> 12 does not cross');
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: 'stored 12 (done): only the recount corrects count0');
      expect(drawn(t).currentValue, 12);
      expect(drawn(t).isCompletedToday, isTrue);
      await done(t);
    });

    testWidgets(
        'CONTROL (the newer write is still out when count0 answers): the '
        'recount is sent then, and the newer write counts after it', (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final t2Held = holdNth(h1Write, 3);
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 3, what: 'T2 out');
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [0, 20],
          reason: 'the recount: no newer write had counted');
      t2Held.complete();
      await pumpUntil(t, () => t2() != null, what: 'T2');
      await settleReal(t, rounds: 10);
      expect(t2(), isTrue);
      expect(pointsSet(), [0, 20, 0], reason: "T2's count is the last SET");
      await done(t);
    });

    testWidgets(
        'CONTROL (B7-F1 stays closed: the newer write fails too): T1 fails '
        'while count0 is out, T2 fails: the recount is sent after count0',
        (t) async {
      refuse(h1Writes: {2, 3});
      final count0 = await t1FailsWhileCount0IsOut(t);
      final t2 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => t2() != null, what: 'T2 fails');
      await settleReal(t, rounds: 6);
      expect(t2(), isFalse);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: "premise: put back to T0's done");
      expect(pointsSet(), [0]);
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: 'T0 stored done: the recount corrects count0');
      await done(t);
    });

    testWidgets(
        "CONTROL (account change while the recount waits): A -> B: nothing "
        'is sent for A or B, and the switch is recorded by the habit list',
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0], reason: 'nothing more sent as or for A');
      expect(pointsSetBy(memberB), isEmpty, reason: 'nothing for B');
      expect(
          reported.where((f) =>
              f.origin == 'LiveHabitNotifier.identity' &&
              '${f.error}'.contains('habit points')),
          hasLength(1),
          reason: "the recount's own owner check refused it");
      await done(t);
    });

    testWidgets('CONTROL (logout while the recount waits): nothing is sent',
        (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      await signOutNow(t);
      final writes = server.writes.length;
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(server.writes.length, writes, reason: 'nothing after the logout');
      expect(pointsSet(), [0]);
      await done(t);
    });

    testWidgets(
        'CONTROL (the widget tree disposed before the recount): the member '
        'is still signed in: the day is corrected once, from the list the '
        'failed tick left, with the habit as T0 saved it', (t) async {
      refuse(h1Writes: {2});
      final count0 = await t1FailsWhileCount0IsOut(t);
      await unmountAll(t);
      count0.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 20]);
      expect(t.takeException(), isNull);
    });

    testWidgets(
        'CONTROL (no failure): nothing is counted until a tick saves; each '
        'saved tick counts once and nothing counts again', (t) async {
      await mount(t);
      await settleReal(t, rounds: 6);
      expect(server.writes, isEmpty, reason: 'drawing writes nothing');
      for (final want in [
        [20],
        [20, 0],
      ]) {
        final tap = said(notifier(t).toggleComplete(h1));
        await pumpUntil(t, () => tap() != null, what: 'a tick');
        await settleReal(t, rounds: 10);
        expect(tap(), isTrue);
        expect(pointsSet(), want);
      }
      await done(t);
    });
  });
}
