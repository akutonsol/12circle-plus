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

// Mission 32 · F4 (M31 integration review S-1 / Q-F2 / U-3, client-only).
//
// A habit H's save counts the day and marks H's newest write. Before F4 that
// own mark REPLACED a mark already on that write (one set by ANOTHER habit's
// count, M31 · B9F1-R7), so if the write then failed, H's recount waited for
// H's own count only: it could be sent while the other habit's count, which
// drew the write, was still out, and that older SET answering last left the
// day one habit's share low. Now H's own count is chained onto the existing
// mark (`_bothAnswered`): the recount waits for both counts.
//
// Habits have target 9. Two habits: 0 / 10 / 20.
//
// Labels (F4 fix round 2: security r2 note R2-1, QA r2 should-fix 3):
// THE = fails on c953e46 (Mission 31, before F4): THE #1 only. Mutant F1 is
//   the c953e46 shape, and under F1 only THE #1 fails (lead_mut_r2.log).
// GUARD = passes on c953e46; fails if the own count is dropped from the
//   chain (mutants F2/F6): GUARD #2 and GUARD #3. They pin the other
//   direction of the change; they do not show the original defect.
// CONTROL = passes on c953e46; GUARD #3's trace with both counts refused,
//   so it also fails under F2/F6 (the recount is still sent, once).
//
// Its own file (not a THE in m31_b9f1r7_other_habit_count_test.dart) so the
// runner, which takes whole files, can run this test alone before and after
// the change; the harness below is that file's, trimmed to what it uses.
//
// MOCKED: support/coach_tools_server.dart (real auth for A; a held answer is
// the one true when the request arrived), as m31_b9f1r7. habit_logs is empty:
// a read draws "not done".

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
    h1 = 'h1-m32f4-${++tests}';
    h2 = 'h2-m32f4-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
  });
  tearDown(resetFailureSink);

  bool Function(Sent) writeOf(String id) => (s) =>
      s.table == 'habit_logs' &&
      s.method == 'POST' &&
      s.who == memberA &&
      s.json['habit_id'] == id;
  bool scoreWriteA(Sent s) =>
      s.table == 'daily_scores' && s.isWrite && s.who == memberA;

  /// [s]'s place (from 1) among the requests of its [kind], in the order sent.
  int numberOf(Sent s, bool Function(Sent) kind) =>
      server.log.where(kind).toList().indexOf(s) + 1;

  List<Object?> written(bool Function(Sent) kind) =>
      [for (final s in server.log.where(kind)) s.json['value']];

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

  /// A's writes of each habit id numbered as given (from 1, per habit, in
  /// the order sent) are refused.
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

  group("M32 · F4: H's own count is chained onto a mark already set", () {
    // Trace on c953e46: T0 (h1 done) is out, held; T1 (h1 not done) waits
    // behind it. h2's tick saves; its count, score write 1 (h1 drawn not
    // done, h2 done: SET 10), is out and held, and marks T1 (after = score
    // write 1). T0 saves; its own count, score write 2 (SET 10), is
    // answered, and T0's own mark REPLACED T1's (after = score write 2). T1
    // is refused: h1 put back to T0's done; the recount waits for score write
    // 2 only and SETS 20 at once, while score write 1 (a stale 10) is still
    // out and can answer last. After F4 the own mark is chained: after =
    // _bothAnswered(score write 1, score write 2), so nothing is sent until
    // score write 1 is answered.
    testWidgets(
        "THE #1 (S-1 trace): h2's count (score write 1) is held and marks T1; "
        "T0 saves, its own count answers; T1 is refused: the recount waits "
        "for h2's count", (t) async {
      refuse({h1: {2}});
      final t0Held = holdNth(writeOf(h1), 1);
      final scoreWrite1 = holdNth(scoreWriteA, 1);
      await mount(t);
      final t0 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9], reason: 'premise: T1 waits for T0');
      // h2's tick answers only once its count is answered: wait for the
      // count to be sent instead.
      unawaited(notifier(t).toggleComplete(h2));
      await pumpUntil(
          t, () => written(writeOf(h2)).length == 1 && pointsSet().length == 1,
          what: "h2 saves, its count is out");
      await settleReal(t, rounds: 6);
      expect(written(writeOf(h2)), [9],
          reason: "premise: h2 is not held behind h1's writes");
      expect(pointsSet(), [10],
          reason: "premise: h2's count (drawing T1: h1 not done), held");
      t0Held.complete();
      await pumpUntil(t, () => t1() != null, what: 'T0 saves, T1 fails');
      await settleReal(t, rounds: 10);
      expect(t0(), isTrue, reason: 'premise: T0 saved');
      expect(written(writeOf(h1)), [9, 0], reason: 'premise: T1 was sent');
      expect(t1(), isFalse, reason: "premise: T1's refusal is said");
      expect(reported, isNotEmpty, reason: "premise: T1's refusal is reported");
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: "premise: h1 put back to T0's done");
      expect(pointsSet(), [10, 10],
          reason: "THE (F4): T0's own count (drawing T1) answered, but the "
              "recount must also wait for h2's count, which drew T1 and is "
              'still out');
      scoreWrite1.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [10, 10, 20],
          reason: 'after both counts: h1 done (T0), h2 done');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    // GUARD #2: THE #1 with the holds reversed (F4 fix round 1: security r1 finding 1,
    // QA r1 should-fix 1). h2's count, score write 1 (h1 drawn not done by
    // T1, h2 done: SET 10), marks T1 and is ANSWERED. T0 saves; its own count,
    // score write 2 (SET 10, drawing T1), is HELD. T1 is refused. The mark
    // must now wait for score write 2: after = _bothAnswered(score write 1,
    // score write 2). Kept as h2's mark alone (score write 1, answered), the
    // recount SETS 20 at once, and score write 2's stale 10 answers last.
    testWidgets(
        "GUARD #2: h2's count (score write 1) marks T1 and answers; T0 saves, "
        'its own count (score write 2) is held; T1 is refused: the recount '
        'waits for score write 2', (t) async {
      refuse({h1: {2}});
      final t0Held = holdNth(writeOf(h1), 1);
      final scoreWrite2 = holdNth(scoreWriteA, 2);
      await mount(t);
      final t0 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9], reason: 'premise: T1 waits for T0');
      // h2's tick answers only once its count is answered.
      final h2Tick = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => h2Tick() != null,
          what: "h2 saves, its count answers");
      await settleReal(t, rounds: 6);
      expect(h2Tick(), isTrue, reason: "premise: h2's tick saved");
      expect(written(writeOf(h2)), [9],
          reason: "premise: h2 is not held behind h1's writes");
      expect(pointsSet(), [10],
          reason: "premise: h2's count (drawing T1: h1 not done), answered");
      expect(written(writeOf(h1)), [9],
          reason: 'premise: T1 still waits for T0 (it is still out)');
      t0Held.complete();
      await pumpUntil(t, () => t1() != null && pointsSet().length == 2,
          what: "T0 saves (its count is out), T1 fails");
      await settleReal(t, rounds: 10);
      expect(written(writeOf(h1)), [9, 0], reason: 'premise: T1 was sent');
      expect(t1(), isFalse, reason: "premise: T1's refusal is said");
      expect(reported, isNotEmpty, reason: "premise: T1's refusal is reported");
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: "premise: T0 saved; h1 put back to T0's done");
      expect(t0(), isNull,
          reason: "premise: T0's own count (score write 2) is held");
      expect(pointsSet(), [10, 10],
          reason: "GUARD (F4): h2's count answered, but the recount must also "
              "wait for T0's own count, which drew T1 and is still out");
      scoreWrite2.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(t0(), isTrue, reason: 'premise: T0 saved');
      expect(pointsSet(), [10, 10, 20],
          reason: 'after both counts: h1 done (T0), h2 done');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    // One habit, three ticks. T0 (h1 done) is out, held; T1 (h1 not done)
    // waits. T0 saves; its count, count0 (score write 1: h1 drawn not done by
    // T1, h2 not done: SET 0), marks T1 and answers. T1 is sent, held; T2 (h1
    // done) is queued behind it and _queue gives T2 T1's mark (count0). T1
    // saves; its count, count1 (score write 2: h1 drawn done by T2: SET 10),
    // is HELD, and marks T2 on top of the inherited mark. T2 is refused: h1
    // put back to T1's "not done". The recount must wait for count1 too:
    // after = _bothAnswered(count0, count1); then SET 0 (T1's save). Kept as
    // the inherited mark alone (count0, answered), it SETS 0 at once and
    // count1's stale 10 answers last.
    Future<void> inheritedThenOwnHeld(WidgetTester t,
        {required bool countsRefused}) async {
      server.failing = (s) {
        final h1Write = writeOf(h1);
        if (h1Write(s) && numberOf(s, h1Write) == 3) return true; // T2
        return countsRefused && scoreWriteA(s) && numberOf(s, scoreWriteA) <= 2;
      };
      final t0Held = holdNth(writeOf(h1), 1);
      final t1Held = holdNth(writeOf(h1), 2);
      final count1 = holdNth(scoreWriteA, 2);
      await mount(t);
      final t0 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9], reason: 'premise: T1 waits for T0');
      t0Held.complete();
      // T0 answers only once its count (count0) is answered.
      await pumpUntil(
          t, () => t0() != null && written(writeOf(h1)).length == 2,
          what: 'T0 saves, count0 answers, T1 is out');
      await settleReal(t, rounds: 6);
      expect(t0(), isTrue, reason: 'premise: T0 saved');
      expect(pointsSet(), [0],
          reason: 'premise: count0 drew T1 (h1 not done), answered');
      expect(written(writeOf(h1)), [9, 0], reason: 'premise: T1 is out, held');
      final t2 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9, 0],
          reason: 'premise: T2 waits for T1 (queued behind it: _queue)');
      expect(pointsSet(), [0], reason: 'premise: no count while T1 is out');
      t1Held.complete();
      await pumpUntil(t, () => t2() != null && pointsSet().length == 2,
          what: 'T1 saves (count1 is out), T2 fails');
      await settleReal(t, rounds: 10);
      expect(written(writeOf(h1)), [9, 0, 9], reason: 'premise: T2 was sent');
      expect(t2(), isFalse, reason: "premise: T2's refusal is said");
      expect(reported, isNotEmpty, reason: "premise: T2's refusal is reported");
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: "premise: T1 saved; h1 put back to T1's not done");
      expect(t1(), isNull, reason: "premise: T1's own count (count1) is held");
      expect(pointsSet(), [0, 10],
          reason: 'GUARD (F4): count0 (inherited by T2) answered, but the '
              "recount must also wait for T1's own count, which drew T2 and "
              'is still out');
      count1.complete();
      await pumpUntil(t, () => pointsSet().length == 3, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(t1(), isTrue, reason: 'premise: T1 saved');
      expect(pointsSet(), [0, 10, 0],
          reason: 'after both counts, sent once: h1 as T1 saved it (not '
              'done), h2 not done');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    }

    testWidgets(
        'GUARD #3: count0 marks T1 and is carried to T2 (_queue); T1 saves, its '
        'own count (count1) is held; T2 is refused: the recount waits for '
        'count1', (t) => inheritedThenOwnHeld(t, countsRefused: false));

    testWidgets(
        'CONTROL: as GUARD #3 with count0 and count1 both refused: the recount '
        'is still sent, once, after both have answered',
        (t) => inheritedThenOwnHeld(t, countsRefused: true));
  });
}
