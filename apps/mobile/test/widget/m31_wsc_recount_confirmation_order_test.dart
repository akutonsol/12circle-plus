import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 31 · Workstream C (OD-M28-03, OWNER_DECISIONS_M19 §E.6).
//
// When the newest write of a habit fails after the day was counted from a
// list that drew it, the day is counted again (`_recount`), with the habit put
// in as it last saved. "Last" was the write STARTED last (its serial). Across
// account generations (A -> B -> A) a write the older list started can be
// CONFIRMED after a newer list's write: the server row then holds the
// later-confirmed one, and the recount put in the other.
//
// The rule pinned here (C.1): the recount puts in the state of the save
// confirmed (processed) last, among the save that took the count and every
// save of the habit after it. A failed write is never confirmed. Forgetting
// what saved (no write or recount waiting) and re-creating it (an older
// generation's write landing later) never changes the result (C.2). Another
// member's save is not this member's (C.1, isolation).
//
// What is drawn on screen afterwards is OD C.5 #3 (undecided): only case #4
// pins it, to show the rollback is unchanged.
//
// One habit, target 9: 20 = done, 0 = not done.
//
// THE = fails on 4811cd2 (start order); CONTROL = passes before and after.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived, so a refused request can
// also be held). The fake stores no write: a read draws what `tables` holds.
// "Reads fail" refuses every GET of habit_logs (a list's in-place reread keeps
// the list it drew), so the list each count is taken from is fixed.
// HOW TO SEE IT FAIL: habit_provider.dart from 4811cd2.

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
  // generations: each test has its own habit id.
  var tests = 0;
  var h1 = 'h1';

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
    h1 = 'h1-m31c-${++tests}';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA)];
  });
  tearDown(resetFailureSink);

  bool h1Write(Sent s) =>
      s.table == 'habit_logs' && s.method == 'POST' && s.json['habit_id'] == h1;
  bool scoreWriteBy(Sent s, String who) =>
      s.table == 'daily_scores' && s.isWrite && s.who == who;
  bool scoreWriteA(Sent s) => scoreWriteBy(s, memberA);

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
  Habit drawn(WidgetTester t) => live(t)
      .read(liveHabitNotifierProvider)
      .requireValue
      .firstWhere((h) => h.id == h1);

  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  /// A's first list L1 is drawn ([startDone] or not). W1, a tick, is out
  /// (h1 write 1), held. A -> B -> A: A's second list L2 reads while W1 is
  /// out, so it draws the start. From then on reads fail. Returns W1's hold.
  Future<Completer<void>> w1OutThenNewGeneration(WidgetTester t,
      {required bool startDone}) async {
    if (startDone) stored(9);
    final w1 = holdNth(h1Write, 1);
    await mount(t);
    expect(drawn(t).isCompletedToday, startDone, reason: 'premise: L1');
    unawaited(notifier(t).toggleComplete(h1));
    await pumpUntil(t, () => written(h1Write).length == 1, what: 'W1 is out');
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    await settleReal(t, rounds: 10);
    expect(drawn(t).isCompletedToday, startDone,
        reason: 'premise: L2 read while W1 was out');
    expect(written(h1Write), [startDone ? 0 : 9], reason: 'premise: W1 only');
    readsFail = true;
    return w1;
  }

  /// R1 (eng_plan finding 2), from [w1OutThenNewGeneration]. On L2 a value
  /// V ([value], no crossing) goes out at once (W1 is another generation's),
  /// held; a tick F waits behind V. V is confirmed FIRST (no count), F goes
  /// out, held and refused. W1 is confirmed SECOND: it counts the day from
  /// L2 drawing F (count C, held) and marks F. F fails; its recount waits
  /// for C. Returns C's hold.
  Future<Completer<void>> r1(WidgetTester t,
      {required bool startDone, required int value}) async {
    refuse(h1Writes: {3});
    final w1 = await w1OutThenNewGeneration(t, startDone: startDone);
    final vHeld = holdNth(h1Write, 2);
    final v = said(notifier(t).updateValue(h1, value));
    await pumpUntil(t, () => written(h1Write).length == 2, what: 'V is out');
    final fHeld = holdNth(h1Write, 3);
    final f = said(notifier(t).toggleComplete(h1));
    await settleReal(t, rounds: 4);
    expect(written(h1Write), [startDone ? 0 : 9, value],
        reason: 'premise: F waits for V (same generation)');
    final count = holdNth(scoreWriteA, 1);
    vHeld.complete();
    await pumpUntil(t, () => v() != null && written(h1Write).length == 3,
        what: 'V confirmed, F out');
    await settleReal(t, rounds: 4);
    expect(v(), isTrue, reason: 'premise: V confirmed first');
    expect(written(h1Write), [startDone ? 0 : 9, value, startDone ? 0 : 9],
        reason: 'premise: F is the third write');
    expect(pointsSet(), isEmpty, reason: 'premise: V did not cross: no count');
    stored(startDone ? 0 : 9); // W1 lands last: the row holds W1
    w1.complete();
    await pumpUntil(t, () => pointsSet().length == 1, what: "W1's count");
    await settleReal(t, rounds: 4);
    expect(pointsSet(), [startDone ? 0 : 20],
        reason: 'premise: W1 confirmed second, counted from L2 drawing F; '
            'C is out, held');
    expect(f(), isNull, reason: 'premise: F is still out');
    fHeld.complete();
    await pumpUntil(t, () => f() != null, what: 'F fails');
    await settleReal(t, rounds: 6);
    expect(f(), isFalse, reason: 'premise: F, the newest, failed');
    expect(pointsSet(), [startDone ? 0 : 20],
        reason: "premise: F's recount waits for C");
    return count;
  }

  group('M31 · WS-C: the recount follows confirmation order', () {
    testWidgets(
        'THE #1 (R1): V (3) on L2 is confirmed before W1 (done) of L1; W1 '
        'counts and marks F; F fails: the recount puts in W1 (done), the '
        'later-confirmed save', (t) async {
      final count = await r1(t, startDone: false, value: 3);
      count.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [20, 20],
          reason: 'THE #1: W1 (done) was confirmed after V (3): the recount '
              "put in V's not done, the later-STARTED save");
      await done(t);
    });

    testWidgets(
        'THE #1b (R1 mirrored): start done; W1 unticks; V (12) on L2 is '
        'confirmed first; F unticks and fails: the recount puts in W1 (not '
        'done)', (t) async {
      final count = await r1(t, startDone: true, value: 12);
      count.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 0],
          reason: 'THE #1b: W1 (not done) was confirmed after V (12): the '
              "recount put in V's done, the later-STARTED save");
      await done(t);
    });

    testWidgets(
        'CONTROL #2 (confirmed in start order): W1 confirmed (counts, marks '
        'F), then V (3); F fails after it is over: the recount puts in V',
        (t) async {
      refuse(h1Writes: {3});
      final w1 = await w1OutThenNewGeneration(t, startDone: false);
      final vHeld = holdNth(h1Write, 2);
      final v = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 2, what: 'V is out');
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9, 3], reason: 'premise: F waits for V');
      final count = holdNth(scoreWriteA, 1);
      w1.complete();
      await pumpUntil(t, () => pointsSet().length == 1, what: "W1's count");
      await settleReal(t, rounds: 4);
      expect(pointsSet(), [20],
          reason: 'premise: W1 counted from L2 drawing F; C is out, held');
      expect(v(), isNull, reason: 'premise: W1 confirmed before V');
      vHeld.complete();
      await pumpUntil(t, () => f() != null, what: 'V confirmed, F fails');
      await settleReal(t, rounds: 10); // F is over and dequeued
      expect(v(), isTrue, reason: 'premise: V confirmed');
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(written(h1Write), [9, 3, 9]);
      expect(pointsSet(), [20], reason: "premise: F's recount waits for C");
      count.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [20, 0],
          reason: 'V (3) was confirmed after W1, and after the mark: the '
              'recount puts in V, even with F over (forget kept for C)');
      await done(t);
    });

    testWidgets(
        'THE #3 (a later-confirmed save after the mark beats the mark): X '
        '(3) of L1 is out; on L2 M (done) saves and counts, marking F; X is '
        'confirmed; F fails: the recount puts in X (not done)', (t) async {
      refuse(h1Writes: {3});
      final xHeld = holdNth(h1Write, 1);
      await mount(t);
      expect(drawn(t).isCompletedToday, isFalse, reason: 'premise: L1');
      final x = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 1, what: 'X is out');
      await switchTo(t, memberB);
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: 'premise: L2 read while X was out');
      readsFail = true;
      final mHeld = holdNth(h1Write, 2);
      final m = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 2,
          what: "M is out (X is another generation's)");
      final fHeld = holdNth(h1Write, 3);
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [3, 9], reason: 'premise: F waits for M');
      final count = holdNth(scoreWriteA, 1);
      mHeld.complete();
      await pumpUntil(t, () => pointsSet().length == 1 &&
          written(h1Write).length == 3, what: "M's count, F out");
      await settleReal(t, rounds: 4);
      // M answers only after its count (held), so "M confirmed" is seen as F
      // going out: F waited for M's write to be over.
      expect(written(h1Write), [3, 9, 0],
          reason: 'premise: M confirmed (F, waiting for it, is out)');
      expect(m(), isNull, reason: 'premise: M waits for its count C');
      expect(pointsSet(), [0],
          reason: 'premise: M counted from L2 drawing F (not done), held');
      expect(x(), isNull, reason: 'premise: M counted before X confirmed');
      xHeld.complete();
      await pumpUntil(t, () => x() != null, what: 'X confirmed');
      await settleReal(t, rounds: 6);
      expect(x(), isTrue, reason: 'premise: X confirmed after the mark');
      expect(pointsSet(), [0], reason: 'premise: X did not cross: no count');
      expect(written(h1Write), [3, 9, 0]);
      fHeld.complete();
      await pumpUntil(t, () => f() != null, what: 'F fails');
      await settleReal(t, rounds: 6);
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(pointsSet(), [0], reason: "premise: F's recount waits for C");
      count.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(m(), isTrue, reason: 'premise: M saved');
      expect(pointsSet(), [0, 0],
          reason: 'THE #3: X (3) was confirmed after M (done): the recount '
              "put in M's done, the later-STARTED save");
      await done(t);
    });

    testWidgets(
        'CONTROL #4 (a failed write is never confirmed): #2 with V refused: '
        'the recount puts in W1 (done); the rollback is as before', (t) async {
      refuse(h1Writes: {2, 3});
      final w1 = await w1OutThenNewGeneration(t, startDone: false);
      final vHeld = holdNth(h1Write, 2);
      final v = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 2, what: 'V is out');
      final fHeld = holdNth(h1Write, 3);
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9, 3], reason: 'premise: F waits for V');
      final count = holdNth(scoreWriteA, 1);
      w1.complete();
      await pumpUntil(t, () => pointsSet().length == 1, what: "W1's count");
      await settleReal(t, rounds: 4);
      expect(pointsSet(), [20],
          reason: 'premise: W1 counted from L2 drawing F; C is out, held');
      vHeld.complete();
      await pumpUntil(t, () => v() != null && written(h1Write).length == 3,
          what: 'V fails, F out');
      await settleReal(t, rounds: 4);
      expect(v(), isTrue,
          reason: 'premise: V failed while followed: F answers for it');
      expect(pointsSet(), [20], reason: 'premise: no recount from V');
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'rollback pin: V put nothing back (F follows)');
      fHeld.complete();
      await pumpUntil(t, () => f() != null, what: 'F fails');
      await settleReal(t, rounds: 6);
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(drawn(t).isCompletedToday, isFalse,
          reason: "rollback pin: F put back to L2's state before V");
      expect(drawn(t).currentValue, 0,
          reason: "rollback pin: F put back to L2's state before V");
      expect(pointsSet(), [20], reason: "premise: F's recount waits for C");
      count.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [20, 20],
          reason: 'V failed: never confirmed; W1 (done) is the last save');
      await done(t);
    });

    testWidgets(
        'CONTROL #5 (R2, forgotten then re-created): V (3) on L2 is '
        'confirmed and over before F is tapped; W1 (done) is confirmed, counts '
        'and marks F; F fails: the recount puts in W1', (t) async {
      refuse(h1Writes: {3});
      final w1 = await w1OutThenNewGeneration(t, startDone: false);
      final vHeld = holdNth(h1Write, 2);
      final v = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 2, what: 'V is out');
      vHeld.complete();
      await pumpUntil(t, () => v() != null, what: 'V confirmed');
      await settleReal(t, rounds: 10); // V is over (dequeued, forgotten)
      expect(v(), isTrue, reason: 'premise: V confirmed');
      expect(pointsSet(), isEmpty, reason: 'premise: V did not cross');
      final fHeld = holdNth(h1Write, 3);
      final f = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 3,
          what: 'F out at once (nothing queued before it)');
      expect(written(h1Write), [9, 3, 9]);
      final count = holdNth(scoreWriteA, 1);
      stored(9); // W1 lands last
      w1.complete();
      await pumpUntil(t, () => pointsSet().length == 1, what: "W1's count");
      await settleReal(t, rounds: 4);
      expect(pointsSet(), [20],
          reason: 'premise: W1 counted from L2 drawing F; C is out, held');
      expect(f(), isNull, reason: 'premise: F still out');
      fHeld.complete();
      await pumpUntil(t, () => f() != null, what: 'F fails');
      await settleReal(t, rounds: 6);
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(pointsSet(), [20], reason: "premise: F's recount waits for C");
      count.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [20, 20],
          reason: "W1 (done) was confirmed after V (3), and is the mark's "
              'own save: re-created after the forget, it is what is put in');
      await done(t);
    });
  });

  group('M31 · WS-C controls: another member is not this member', () {
    /// A double tap: T0 (done, write 1) is out, held; T1 (not done, write
    /// 2) waits. T0 lands and counts from the list drawing T1: count0 = 0,
    /// held. T1 fails (refused); its recount waits for count0 with T0's
    /// done as the mark.
    Future<Completer<void>> t1FailsWhileCount0IsOut(WidgetTester t) async {
      refuse(h1Writes: {2});
      final count0 = holdNth(scoreWriteA, 1);
      await mount(t);
      final t0 = holdNth(h1Write, 1);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 1, what: 'T0 is out');
      final t1 = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9], reason: 'premise: T1 waits for T0');
      t0.complete();
      await pumpUntil(t, () => t1() != null && pointsSet().length == 1,
          what: 'T1 fails, count0 is out');
      await settleReal(t, rounds: 10);
      expect(t1(), isFalse, reason: 'premise: T1, the newest, failed');
      expect(pointsSet(), [0], reason: 'premise: count0 is out, held');
      stored(9); // T0 stored done for A
      return count0;
    }

    testWidgets(
        "CONTROL #6a: A's recount waits; B saves a value 3 of a habit with "
        "the same id (the newest save of all); back to A: A's recount puts in "
        "A's T0", (t) async {
      server.tables['client_habits'] = [habit(h1, memberA), habit(h1, memberB)];
      final count0 = await t1FailsWhileCount0IsOut(t);
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isFalse, reason: "premise: B's list");
      final threeB = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => threeB() != null, what: "B's value 3");
      await settleReal(t, rounds: 6);
      expect(threeB(), isTrue, reason: "premise: B's 3 confirmed");
      expect(written(h1Write), [9, 0, 3]);
      expect(pointsSetBy(memberB), isEmpty, reason: "premise: B's 3: no count");
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: "A's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: "A's h1 last saved T0 (done): B's save is not A's");
      expect(pointsSetBy(memberB), isEmpty);
      await done(t);
    });

    testWidgets(
        "CONTROL #6b: as #6a, but B's value is held across B -> A and is "
        "confirmed while A is signed in, before count0: A's recount puts in "
        "A's T0", (t) async {
      server.tables['client_habits'] = [habit(h1, memberA), habit(h1, memberB)];
      final count0 = await t1FailsWhileCount0IsOut(t);
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isFalse, reason: "premise: B's list");
      final bHeld = holdNth(h1Write, 3);
      final threeB = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 3,
          what: "B's value 3 is out");
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      expect(threeB(), isNull, reason: "premise: B's 3 still out");
      bHeld.complete();
      await pumpUntil(t, () => threeB() != null, what: "B's 3 answered");
      await settleReal(t, rounds: 6);
      expect(Supabase.instance.client.auth.currentUser?.id, memberA,
          reason: "premise: B's save was confirmed while A was signed in");
      expect(threeB(), isTrue, reason: "premise: B's 3 confirmed");
      expect(pointsSet(), [0], reason: "premise: A's recount waits");
      expect(pointsSetBy(memberB), isEmpty, reason: "premise: B's 3: no count");
      count0.complete();
      await pumpUntil(t, () => pointsSet().length == 2, what: "A's recount");
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0, 20],
          reason: "A's h1 last saved T0 (done): B's save is not A's");
      expect(pointsSetBy(memberB), isEmpty);
      await done(t);
    });
  });

  // Mission 31 · WS-C fix round 1 (qa_r1 findings 1 and 7).
  group('M31 · WS-C: saves recorded without a count', () {
    Iterable<AppFailure> since(int n) => reported.skip(n);
    bool refusedTick(AppFailure r) =>
        r.origin == 'LiveHabitNotifier.toggleComplete';
    bool pointsRefused(AppFailure r) =>
        r.origin == 'LiveHabitNotifier.identity' &&
        '${r.error}'.contains('habit points');

    /// qa_r1 finding 1. L1 draws not done; W1 (done, write 1) is out, held.
    /// The row holds done from then on, so A's L2 draws done. On L2, V (3,
    /// write 2) crosses (done -> not done) and counts from L2 drawing F (a
    /// tick, done, waiting behind V): C = 20, held; the mark is V (not done).
    /// W1 is confirmed while [whileSignedIn] (B, or nobody) is signed in: it
    /// is recorded as A's last save, but takes no count and sets no mark.
    /// Back to A; C goes; F (write 3) is refused: the recount puts in the
    /// save confirmed last, W1 (done). Without W1's record (QA mutant Q8) or
    /// by start order (4811cd2: W1 started before V) it put in V: [20, 0].
    Future<void> w1RecordedNotCounted(WidgetTester t,
        {required String? whileSignedIn}) async {
      refuse(h1Writes: {3});
      final w1Held = holdNth(h1Write, 1);
      await mount(t);
      expect(drawn(t).isCompletedToday, isFalse, reason: 'premise: L1');
      final w1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written(h1Write).length == 1, what: 'W1 is out');
      stored(9); // the row as W1 leaves it
      await switchTo(t, memberB);
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'premise: L2 drew the row (done) while W1 was out');
      expect(written(h1Write), [9], reason: 'premise: W1 only');
      readsFail = true;
      final count = holdNth(scoreWriteA, 1);
      final vHeld = holdNth(h1Write, 2);
      final v = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 2,
          what: "V is out (W1 is another generation's)");
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9, 3], reason: 'premise: F waits for V');
      vHeld.complete();
      await pumpUntil(t, () => pointsSet().length == 1, what: "V's count");
      await settleReal(t, rounds: 4);
      expect(pointsSet(), [20],
          reason: 'premise: V crossed and counted from L2 drawing F (done); '
              'C is out, held');
      expect(v(), isNull, reason: 'premise: V waits for its count C');
      expect(written(h1Write), [9, 3],
          reason: "premise: F waits for V's write to be over");
      expect(w1(), isNull, reason: 'premise: W1 still out');
      if (whileSignedIn == null) {
        await signOutNow(t);
      } else {
        await switchTo(t, whileSignedIn);
      }
      expect(Supabase.instance.client.auth.currentUser?.id, whileSignedIn,
          reason: 'premise: W1 is confirmed while A is not signed in');
      final n = reported.length;
      w1Held.complete();
      await pumpUntil(t, () => w1() != null, what: 'W1 answered');
      await settleReal(t, rounds: 6);
      expect(w1(), isTrue, reason: 'premise: W1 answered');
      expect(since(n).where(refusedTick), isEmpty,
          reason: 'premise: W1 saved (it was not refused)');
      expect(since(n).where(pointsRefused), hasLength(1),
          reason: "premise: W1's count was refused: A is not signed in");
      expect(pointsSet(), [20], reason: 'premise: W1 took no count');
      expect(pointsSetBy(memberB), isEmpty);
      expect(written(h1Write), [9, 3], reason: 'premise: F still waits');
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      expect(written(h1Write), [9, 3], reason: 'premise: F still waits for C');
      expect(pointsSet(), [20], reason: 'premise: C still held');
      count.complete();
      await pumpUntil(t, () => f() != null, what: 'V over, F refused');
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(v(), isTrue, reason: 'premise: V saved');
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(written(h1Write), [9, 3, 9]);
      expect(pointsSetBy(memberB), isEmpty);
      expect(pointsSet(), [20, 20],
          reason: 'W1 (done) was confirmed after V (3), with no count: the '
              "recount put in V's not done (W1 not recorded, or by start "
              'order)');
      await done(t);
    }

    testWidgets(
        'THE #1c (qa_r1 F1a): W1 is confirmed while B is signed in: recorded, '
        'not counted; back to A, F fails: the recount puts in W1 (done)',
        (t) => w1RecordedNotCounted(t, whileSignedIn: memberB));

    testWidgets(
        'THE #6c (qa_r1 F1b, re-entry after sign-out): W1 is confirmed while '
        'no one is signed in; A signs in again, F fails: the recount puts in '
        'W1 (done)',
        (t) => w1RecordedNotCounted(t, whileSignedIn: null));

    testWidgets(
        'CONTROL #S (qa_r1 F7, numbered per step): a series 3 then 4 on L2; '
        'W1 (done) of L1 is confirmed between the steps, counts and marks F; '
        'step 4 (no count) is confirmed after it; F fails: the recount puts '
        'in step 4 (not done)', (t) async {
      // A series numbered once (at its first confirmed step) would give step
      // 4 a number below W1's mark, and the recount would put in W1: [20, 20].
      refuse(h1Writes: {4});
      final w1 = await w1OutThenNewGeneration(t, startDone: false);
      final s1Held = holdNth(h1Write, 2);
      final s1 = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 2,
          what: 'step 3 is out');
      final s2Held = holdNth(h1Write, 3);
      final s2 = said(notifier(t).updateValue(h1, 4));
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9, 3],
          reason: 'premise: step 4 waits in the series, F behind it');
      s1Held.complete();
      await pumpUntil(t, () => s1() != null && written(h1Write).length == 3,
          what: 'step 3 confirmed, step 4 out');
      await settleReal(t, rounds: 4);
      expect(s1(), isTrue, reason: 'premise: step 3 confirmed');
      expect(written(h1Write), [9, 3, 4]);
      expect(pointsSet(), isEmpty, reason: 'premise: step 3 did not cross');
      w1.complete();
      await pumpUntil(t, () => pointsSet().length == 1, what: "W1's count");
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [20],
          reason: 'premise: W1 confirmed between the steps; it counted from '
              'L2 drawing F (done) and marks F');
      expect(s2(), isNull, reason: 'premise: step 4 still out');
      expect(written(h1Write), [9, 3, 4], reason: 'premise: F waits');
      s2Held.complete();
      await pumpUntil(t, () => f() != null, what: 'step 4 confirmed, F fails');
      await pumpUntil(t, () => pointsSet().length == 2, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(s2(), isTrue, reason: 'premise: step 4 confirmed');
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(written(h1Write), [9, 3, 4, 9]);
      expect(pointsSet(), [20, 0],
          reason: "step 4 (not done) was confirmed after W1's mark, without a "
              'count: it is what the recount puts in');
      await done(t);
    });

    testWidgets(
        'CONTROL #4b (qa_r1 F7, both writes fail): W1 and F are refused, V '
        '(3) is confirmed: no count, no recount', (t) async {
      refuse(h1Writes: {1, 3});
      final w1 = await w1OutThenNewGeneration(t, startDone: false);
      final vHeld = holdNth(h1Write, 2);
      final v = said(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written(h1Write).length == 2, what: 'V is out');
      final fHeld = holdNth(h1Write, 3);
      final f = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(h1Write), [9, 3], reason: 'premise: F waits for V');
      vHeld.complete();
      await pumpUntil(t, () => v() != null && written(h1Write).length == 3,
          what: 'V confirmed, F out');
      await settleReal(t, rounds: 4);
      expect(v(), isTrue, reason: 'premise: V confirmed');
      expect(pointsSet(), isEmpty, reason: 'premise: V did not cross');
      final n = reported.length;
      w1.complete();
      await pumpUntil(t, () => since(n).any(refusedTick), what: 'W1 refused');
      await settleReal(t, rounds: 6);
      expect(since(n).where(refusedTick), hasLength(1),
          reason: 'premise: W1 refused');
      expect(pointsSet(), isEmpty,
          reason: 'a refused W1 counts nothing (it would count 20 from L2 '
              'drawing F)');
      expect(f(), isNull, reason: 'premise: F still out');
      fHeld.complete();
      await pumpUntil(t, () => f() != null, what: 'F refused');
      await settleReal(t, rounds: 10);
      expect(f(), isFalse, reason: 'premise: F, the newest, failed');
      expect(since(n).where(refusedTick), hasLength(2),
          reason: 'premise: W1 and F refused, nothing else of the tick path');
      expect(written(h1Write), [9, 3, 9]);
      expect(pointsSet(), isEmpty,
          reason: 'no confirmed save counted: no mark, so no recount');
      await done(t);
    });
  });
}
