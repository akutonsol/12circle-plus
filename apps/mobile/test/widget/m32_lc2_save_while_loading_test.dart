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

// Mission 32 · LC-2 (REVIEW_B9_F1 · B9F1-R2, pre-existing): a write that
// SAVES while its list is LOADING never counts the day.
//
// `_scoreSaved` counts from `state.valueOrNull ?? []` while the list is
// drawn. While it loads after `reload()` (habit_screen.dart: the add-habit
// sheet's onAdded, the error state's retry) or after a failed read
// (AsyncValue.error) that is EMPTY: `addHabitPoints(0, 0)` returns at once
// (score_service.dart `if (total == 0) return;`) and `allHabitsToday` is
// skipped (`updated.isNotEmpty`). The reload that then draws the saved state
// counts nothing either. M18 · CH-1: a saved completion earns.
//
// Every scenario has h2 stored done and h1 not done (target 9 each), so the
// saved completion of h1 completes the day: CH-1 expects habits_points SET
// to 20 (2 of 2) and both habit_complete:h1 and habits_all asked for.
//
//   A.  tick h1 (held); the server stores it; reload() (its read held, so
//       the list is loading); the tick saves; then the reload draws.
//   A2. as A, with a VALUE 9 that crosses the target instead of a tick.
//   B1. CONTROL: the FIRST read failed (AsyncValue.error). No write can start
//       from it (`_mine` finds no habit: HabitNotListed, nothing sent), so
//       "a tick saves after a failed first read" is not reachable here.
//   B2. the reachable error variant: tick h1 (held); reload() FAILS (error
//       state, nothing drawn); the tick saves; the member retries and the
//       list draws the saved state.
//
// Expected-outcome assertions are made only once a list holding the save is
// drawn, so they do not presume a fix shape (count at the save from the last
// loaded list, or after the reload settles).
//
// Phase 2 (shape S3): such a save owes the day's count; the next read that
// draws pays it, once. The second group pins (i) several owed saves, one
// count; (ii) no second payment; (iii) a replaced list or another account
// while owed: a refused follower's recount went out at once, as on base (it
// does not wait for the owed count), the owed count is dropped (an OPEN
// OWNER ITEM), nothing is counted for the wrong account; (iv) the B9-F1 drop
// rule still holds when the newer save lands while the list loads.
// Fix round 2: (v) the overlay (a read older than the save); (vi) no
// habits_all from a payment while a counted habit has a write out
// (security S-1); (vii) a payment, then a recount of a write it marked;
// (viii) a failed read keeps the count owed; (ix) an untick while loading.
//
// MOCKED: support/coach_tools_server.dart (real auth; a held answer is the
// one true when the request arrived). The fake stores no write: a test puts
// the saved row in `tables` itself, before the read that should see it.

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

  Map<String, Object?> doneLog(String id) => {
        'habit_id': id,
        'user_id': memberA,
        'logged_date': today(),
        'value': 9,
        'completed': true,
      };

  setUp(() {
    h1 = 'h1-m32lc2-${++tests}';
    h2 = 'h2-m32lc2-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
    // h2 stored done; h1 not.
    server.tables['habit_logs'] = [doneLog(h2)];
  });
  tearDown(resetFailureSink);

  bool writeOfH1(Sent s) =>
      s.table == 'habit_logs' &&
      s.method == 'POST' &&
      s.who == memberA &&
      s.json['habit_id'] == h1;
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

  /// What A's award_points calls asked for, in the order sent.
  List<String> awards() => [
        for (final s in server.log)
          if (s.table == 'award_points' && s.who == memberA)
            [
              s.json['p_action'],
              if (s.json['p_ref_id'] != null) s.json['p_ref_id'],
            ].join(':'),
      ];

  /// h1 is stored done from now on (the server committed the write).
  void storeH1Done() =>
      server.tables['habit_logs'] = [doneLog(h1), doneLog(h2)];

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
    expect(drawnOf(t, h2).isCompletedToday, isTrue,
        reason: 'premise: h2 drawn done');
    expect(pointsSet(), isEmpty, reason: 'premise: nothing counted at mount');
    expect(awards(), isEmpty, reason: 'premise: nothing awarded at mount');
  }

  int habitsAll() => awards().where((a) => a == 'habits_all').length;

  /// CH-1: the saved completion of h1, with h2 done, earns the full day.
  /// Exactly one count (SET 20) and one habits_all (QA r1 F6).
  void expectDayCounted(String scenario) {
    final points = pointsSet();
    final got = awards();
    final actual = 'actual: habits_points SET $points, awards $got';
    expect(points, isNotEmpty,
        reason: '$scenario CH-1: the saved completion counts the day '
            '(expected SET 20); $actual');
    expect(points, [20],
        reason: '$scenario CH-1: h1 (saved) and h2 done: 2 of 2, counted '
            'once; $actual');
    expect(got, contains('habit_complete:$h1'),
        reason: '$scenario CH-1: habit_complete for h1; $actual');
    expect(habitsAll(), 1,
        reason: '$scenario CH-1: every habit done today, asked for once; '
            '$actual');
  }

  /// h1's write ([start]) is out, held; the server stores it; reload() is
  /// called with its read held, so the list is loading; the write saves;
  /// then the reload draws. Checks every premise.
  Future<void> saveWhileReloading(WidgetTester t,
      {required Future<bool> Function() start,
      required Object? sentValue}) async {
    final writeHeld = holdNext(writeOfH1);
    await mount(t);
    expectMounted(t);

    // 1. h1's write is out, held: drawn done (optimistic).
    final answer = said(start());
    await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
        what: "h1's write is out");
    expect(sentOf(writeOfH1).single.json['completed'], isTrue,
        reason: 'premise: the write makes h1 done');
    expect(sentOf(writeOfH1).single.json['value'], sentValue);
    expect(drawnOf(t, h1).isCompletedToday, isTrue,
        reason: 'premise: h1 drawn done (optimistic)');

    // 2. The server commits it (its answer is still held).
    storeH1Done();

    // 3. reload(): its read is held, so the list is loading.
    final readHeld = holdNext(habitsReadA);
    final reads = sentOf(habitsReadA).length;
    unawaited(notifier(t).reload());
    await pumpUntil(t, () => sentOf(habitsReadA).length == reads + 1,
        what: "the reload's read is out");
    expect(listOf(t).isLoading, isTrue, reason: 'premise: the list is loading');
    expect(listOf(t).valueOrNull, isNull,
        reason: 'premise: nothing is drawn while it loads');

    // 4. The write saves while the list is loading.
    writeHeld.complete();
    await pumpUntil(t, () => answer() != null, what: 'the write answers');
    await settleReal(t, rounds: 14);
    expect(answer(), isTrue, reason: 'premise: the write saved');
    expect(listOf(t).isLoading, isTrue,
        reason: 'premise: it saved (and its count ran) while loading');
    expect(sentOf(writeOfH1).length, 1,
        reason: 'premise: one write of h1, nothing else');

    // 5. The reload draws the saved state.
    readHeld.complete();
    await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
    await settleReal(t, rounds: 14);
    expect(drawnOf(t, h1).isCompletedToday, isTrue,
        reason: 'premise: the fresh list holds the save');
    expect(drawnOf(t, h2).isCompletedToday, isTrue,
        reason: 'premise: the fresh list holds h2 done');
    // (HabitReminderService.schedule reports that the notifications plugin is
    // not initialised in tests: harness noise, not a habit write or count.)
    expect(
        reported.where((f) => f.origin.startsWith('LiveHabitNotifier')),
        isEmpty,
        reason: 'premise: no habit write, read or count failed');
  }

  group('M32 · LC-2: a write that saves while its list is loading', () {
    testWidgets(
        'A: a tick of h1 saves while reload() loads; the reload draws it: '
        'CH-1 counts the day (SET 20, habit_complete, habits_all)', (t) async {
      await saveWhileReloading(t,
          start: () => notifier(t).toggleComplete(h1), sentValue: 9);
      expectDayCounted('A');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'A2: a value 9 (crossing) of h1 saves while reload() loads; the '
        'reload draws it: CH-1 counts the day (SET 20, both awards)',
        (t) async {
      await saveWhileReloading(t,
          start: () => notifier(t).updateValue(h1, 9), sentValue: 9);
      expectDayCounted('A2');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'CONTROL B1: the first read failed (error state): no write can start '
        'from it (HabitNotListed, nothing sent), so nothing to count',
        (t) async {
      server.failing = habitsReadA;
      await mount(t);
      expect(listOf(t).hasError, isTrue,
          reason: 'premise: the first read failed');
      expect(listOf(t).valueOrNull, isNull,
          reason: 'premise: nothing is drawn');

      final tick = await notifier(t).toggleComplete(h1);
      await settleReal(t, rounds: 6);
      expect(tick, isFalse, reason: 'not one of the drawn habits');
      expect(notifier(t).failureOf(h1), isA<HabitNotListed>());
      expect(sentOf(writeOfH1), isEmpty, reason: 'no write was sent');
      expect(pointsSet(), isEmpty);
      expect(awards(), isEmpty);

      final value = await notifier(t).updateValue(h1, 9);
      await settleReal(t, rounds: 6);
      expect(value, isFalse);
      expect(sentOf(writeOfH1), isEmpty, reason: 'no write was sent');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'B2: a tick of h1 is out; reload() fails (error state); the tick '
        'saves; the retry draws it: CH-1 counts the day', (t) async {
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      // 1. The tick is out, held.
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'the tick is out');
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: drawn done (optimistic)');
      storeH1Done();

      // 2. reload() fails: error state, nothing drawn.
      final failedRead = sentOf(habitsReadA).length + 1;
      server.failing =
          (s) => habitsReadA(s) && sentOf(habitsReadA).indexOf(s) + 1 == failedRead;
      await notifier(t).reload();
      await settleReal(t, rounds: 6);
      expect(listOf(t).hasError, isTrue, reason: 'premise: the reload failed');
      expect(listOf(t).valueOrNull, isNull,
          reason: 'premise: nothing is drawn in the error state');

      // 3. The tick saves in the error state.
      writeHeld.complete();
      await pumpUntil(t, () => tick() != null, what: 'the tick answers');
      await settleReal(t, rounds: 14);
      expect(tick(), isTrue, reason: 'premise: the tick saved');
      expect(listOf(t).hasError, isTrue,
          reason: 'premise: it saved (and its count ran) in the error state');

      // 4. The member retries (the error state's retry calls reload()).
      await notifier(t).reload();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the retry draws');
      await settleReal(t, rounds: 14);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'premise: the retry draws the save');
      expect(drawnOf(t, h2).isCompletedToday, isTrue);
      expect(sentOf(writeOfH1).length, 1,
          reason: 'premise: one write of h1, nothing else');

      expectDayCounted('B2');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  // ── Phase 2 (shape S3): the owed count ──────────────────────────────────
  group('M32 · LC-2 · S3: the count owed while nothing is drawn', () {
    bool Function(Sent) writeOf(String Function() id) => (s) =>
        s.table == 'habit_logs' &&
        s.method == 'POST' &&
        s.who == memberA &&
        s.json['habit_id'] == id();
    final writeOfH2 = writeOf(() => h2);
    bool scoreWriteBy(Sent s, String who) =>
        s.table == 'daily_scores' && s.isWrite && s.who == who;
    int numberOf(Sent s, bool Function(Sent) kind) =>
        server.log.where(kind).toList().indexOf(s) + 1;

    /// reload() with its read held: the list is loading. The hold.
    Future<Completer<void>> reloadHeld(WidgetTester t) async {
      final readHeld = holdNext(habitsReadA);
      final reads = sentOf(habitsReadA).length;
      unawaited(notifier(t).reload());
      await pumpUntil(t, () => sentOf(habitsReadA).length == reads + 1,
          what: "the reload's read is out");
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: the list is loading');
      expect(listOf(t).valueOrNull, isNull,
          reason: 'premise: nothing is drawn while it loads');
      return readHeld;
    }

    testWidgets(
        '(i) two habits save while the list loads: one count, from the list '
        'the reload draws (SET 20 once, habits_all once)', (t) async {
      server.tables['habit_logs'] = []; // neither done
      final w1 = holdNext(writeOfH1);
      final w2 = holdNext(writeOfH2);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isFalse, reason: 'premise');
      expect(drawnOf(t, h2).isCompletedToday, isFalse, reason: 'premise');

      final tick1 = said(notifier(t).toggleComplete(h1));
      final tick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t,
          () => sentOf(writeOfH1).length == 1 && sentOf(writeOfH2).length == 1,
          what: 'both ticks are out');
      storeH1Done(); // h1 and h2 stored done
      final readHeld = await reloadHeld(t);

      w1.complete();
      w2.complete();
      await pumpUntil(t, () => tick1() != null && tick2() != null,
          what: 'both ticks answer');
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: 'premise: saved');
      expect(tick2(), isTrue, reason: 'premise: saved');
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: both saved while loading');
      expect(pointsSet(), isEmpty,
          reason: 'nothing is counted from nothing drawn');

      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [20],
          reason: 'two owed saves are ONE count, from the fresh list');
      expect(awards(), containsAll(['habit_complete:$h1', 'habit_complete:$h2']));
      expect(habitsAll(), 1, reason: 'habits_all asked for once');
      expect(
          reported.where((f) => f.origin.startsWith('LiveHabitNotifier')),
          isEmpty);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        '(ii) an owed count is paid once; a normal count after it counts '
        'normally: no second payment, no duplicate habits_all', (t) async {
      final h3 = 'h3-m32lc2-$tests';
      server.tables['client_habits'] = [
        habit(h1, memberA),
        habit(h2, memberA),
        habit(h3, memberA),
      ];
      await saveWhileReloading(t,
          start: () => notifier(t).toggleComplete(h1), sentValue: 9);
      expect(drawnOf(t, h3).isCompletedToday, isFalse, reason: 'premise');
      expect(pointsSet(), [13],
          reason: 'the owed count: h1 (saved) and h2 done, h3 not: 2 of 3');
      expect(habitsAll(), 0, reason: 'not every habit is done');

      // A normal count: the list is drawn.
      final tick3 = await notifier(t).toggleComplete(h3);
      await settleReal(t, rounds: 14);
      expect(tick3, isTrue);
      expect(pointsSet(), [13, 20],
          reason: 'the normal count, once; the owed count is not paid again');
      expect(habitsAll(), 1, reason: 'habits_all once, from the normal count');

      // A later read pays nothing: the owed count was paid.
      await notifier(t).reload();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [13, 20], reason: 'no second payment');
      expect(habitsAll(), 1);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    /// h1 ticked (A, held), then unticked (A', refused). The server commits
    /// A; reload() loads (held); A saves while loading (owed); A' fails, and
    /// its recount goes out AT ONCE, as on base (QA r1 F2: it does not wait
    /// for the owed count, so it is not lost if the session then ends). The
    /// reload's read hold, returned.
    Future<Completer<void>> owedWithRefusedFollower(WidgetTester t) async {
      server.failing = (s) => writeOfH1(s) && numberOf(s, writeOfH1) == 2;
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      final tickA = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'A is out');
      final untickA2 = said(notifier(t).toggleComplete(h1));
      storeH1Done();
      final readHeld = await reloadHeld(t);

      writeHeld.complete();
      await pumpUntil(t, () => tickA() != null && untickA2() != null,
          what: 'A and A2 answer');
      await settleReal(t, rounds: 14);
      expect(tickA(), isTrue, reason: 'premise: A saved');
      expect(untickA2(), isFalse, reason: "premise: A' was refused");
      expect(sentOf(writeOfH1).length, 2);
      expect(sentOf(writeOfH1).last.json['completed'], isFalse,
          reason: "premise: A' unticks");
      expect(listOf(t).isLoading, isTrue, reason: 'premise: still loading');
      await pumpUntil(t, () => pointsSet().isNotEmpty,
          what: "A''s recount goes out while the count is still owed");
      await settleReal(t, rounds: 6);
      expect(pointsSet(), [20],
          reason: "A''s recount, at once, by the existing rule (A saved "
              'done, h2 done), as on base; not chained behind the owed count');
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: still loading, the count still owed');
      return readHeld;
    }

    testWidgets(
        '(iii-a) the list is replaced while a count is owed: the owed count '
        'is dropped (OPEN OWNER ITEM); the recount already went out',
        (t) async {
      final readHeld = await owedWithRefusedFollower(t);

      live(t).invalidate(liveHabitNotifierProvider);
      await settleReal(t, rounds: 14);
      readHeld.complete(); // the replaced list's read: not drawn, pays nothing
      await settleReal(t, rounds: 14);

      expect(pointsSet(), [20],
          reason: "A''s recount only; the owed count itself was dropped, not "
              'paid, and the new list pays nothing');
      expect(awards(), contains('habit_complete:$h1'));
      expect(habitsAll(), 0,
          reason: 'dropped with the owed count (open owner item)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        '(iii-b) another account signs in while a count is owed: the recount '
        "for A went out before the switch, as on base; nothing hangs and "
        'nothing is counted for B', (t) async {
      final readHeld = await owedWithRefusedFollower(t);
      final aSets = server.log.where(scoreWriteA).length;
      expect(aSets, 1,
          reason: "premise: A''s recount was sent while A was signed in");

      await t.runAsync(() => signInAs(memberB));
      await settleReal(t, rounds: 14);
      readHeld.complete();
      await settleReal(t, rounds: 14);

      expect(pointsSet(), [20],
          reason: "A's day: A''s recount (sent before the switch), nothing "
              'after it; the owed count was dropped');
      expect(server.log.where((s) => scoreWriteBy(s, memberB)), isEmpty,
          reason: "nothing counted for B from A's habits");
      expect(habitsAll(), 0);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        "(iv) B9-F1, same list, loading: an older write's recount is still "
        'dropped once a newer save lands while the list loads', (t) async {
      server.tables['habit_logs'] = []; // neither done
      bool scoreWriteA(Sent s) => scoreWriteBy(s, memberA);
      // A (h1's first write) is refused, held; h2's count's write is held.
      server.failing = (s) => writeOfH1(s) && numberOf(s, writeOfH1) == 1;
      final aHeld = holdNext(writeOfH1);
      final c2Held = holdNext(scoreWriteA);
      await mount(t);

      // 1. A (tick h1) is out; h2's tick saves and counts (held): A is marked.
      final tickA = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'A is out');
      server.tables['habit_logs'] = [doneLog(h2)];
      // (Its answer waits for its count, which is held.)
      final tick2 = said(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => sentOf(scoreWriteA).length == 1,
          what: "h2's count is out (held)");

      // 2. A fails: its recount waits on h2's count.
      aHeld.complete();
      await pumpUntil(t, () => tickA() != null, what: 'A answers');
      await settleReal(t, rounds: 6);
      expect(tickA(), isFalse, reason: 'premise: A refused');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: put back');

      // 3. B (tick h1 again) is out; the server commits it; reload() loads.
      final bHeld = holdNext(writeOfH1);
      final tickB = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 2,
          what: 'B is out');
      storeH1Done();
      final readHeld = await reloadHeld(t);

      // 4. B saves while loading (owed); then h2's count lands.
      bHeld.complete();
      await pumpUntil(t, () => tickB() != null, what: 'B answers');
      await settleReal(t, rounds: 6);
      expect(tickB(), isTrue, reason: 'premise: B saved');
      expect(listOf(t).isLoading, isTrue, reason: 'premise: B saved loading');
      c2Held.complete();
      await pumpUntil(t, () => tick2() != null, what: "h2's tick answers");
      await settleReal(t, rounds: 14);
      expect(tick2(), isTrue);
      expect(pointsSet(), [20],
          reason: "h2's count only: A's recount is dropped (B, newer, has "
              'counted the day), never sent after it');

      // 5. The reload draws: the owed count is paid.
      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [20, 20],
          reason: "h2's count, then the owed one: no recount of A (it would "
              'SET 10 from the list A was made on)');
      expect(habitsAll(), 2,
          reason: "h2's normal count asked once, the owed payment once "
              '(QA r1 F6: exactly 2)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    bool logsReadA(Sent s) =>
        s.table == 'habit_logs' && s.method == 'GET' && s.who == memberA;

    testWidgets(
        '(v) OVERLAY THE (QA r1 F1, security S-2): the read is asked BEFORE '
        'the server stores the tick, the tick saves while it loads, and the '
        'read draws h1 NOT done: the confirmed save is counted (SET 20, '
        'habits_all once)', (t) async {
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'the tick is out');

      // reload() while the row is still the old one: every request of the
      // read is answered with the table as it was when it arrived.
      final logsBefore = sentOf(logsReadA).length;
      final readHeld = await reloadHeld(t);
      await pumpUntil(t, () => sentOf(logsReadA).length >= logsBefore + 2,
          what: "the reload's log reads have arrived");
      storeH1Done(); // committed only now, after the read was asked

      writeHeld.complete();
      await pumpUntil(t, () => tick() != null, what: 'the tick answers');
      await settleReal(t, rounds: 14);
      expect(tick(), isTrue, reason: 'premise: the tick saved');
      expect(listOf(t).isLoading, isTrue,
          reason: 'premise: it saved while loading (confirmed after asked)');
      expect(pointsSet(), isEmpty, reason: 'premise: the count is owed');

      // M32 · LC-3: the stale draw is now followed by a re-read. Its
      // client_habits GET (the next one after the reload's) is held, so the
      // stale draw, on which the payment overlays, is still what is checked.
      final rereadHeld = holdNext(habitsReadA);
      final habitsReadsBefore = sentOf(habitsReadA).length;
      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: the read is older than the save (stale row), '
              "drawn while LC-3's re-read is held");
      expect(drawnOf(t, h2).isCompletedToday, isTrue, reason: 'premise');

      expect(pointsSet(), [20],
          reason: 'h1 counted as its save confirmed it (after the read was '
              'asked), h2 as drawn: 2 of 2. Without the overlay: SET 10');
      expect(habitsAll(), 1,
          reason: 'the owed save made h1 done and every habit counted is '
              'done; no write is out');
      expect(awards(), contains('habit_complete:$h1'));
      expect(
          reported.where((f) => f.origin.startsWith('LiveHabitNotifier')),
          isEmpty);

      // M32 · LC-3: the re-read answers; h1 is drawn as the server has it.
      expect(sentOf(habitsReadA).length, habitsReadsBefore + 1,
          reason: "M32 · LC-3: the re-read's GET is out, held");
      rereadHeld.complete();
      await pumpUntil(t, () => drawnOf(t, h1).isCompletedToday,
          what: "LC-3's re-read draws h1 done");
      await settleReal(t, rounds: 14);
      expect(drawnOf(t, h1).isCompletedToday, isTrue,
          reason: 'M32 · LC-3: the re-read draws the saved tick');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        '(vi) S-1 THE (security r1 S-1): tick h1 then untick it; the tick '
        'saves while loading (owed), the untick is stored and its answer '
        'held, the read draws h1 not done: NO habits_all from the payment; '
        'the untick then counts the day right', (t) async {
      final t1Held = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      // 1. T1 (tick) is out, held; T2 (untick) waits behind it, and is held
      //    when it is sent.
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'T1 is out');
      final untick2 = said(notifier(t).toggleComplete(h1));
      final t2Held =
          hold((s) => writeOfH1(s) && sentOf(writeOfH1).length == 2);

      // 2. reload(): its read is held. Its answer (h1 not done) is the table
      //    as it is after T2 is stored: the read's requests reach the server
      //    after T2's write (security trace step 5).
      final readHeld = await reloadHeld(t);

      // 3. T1 saves while loading (owed, done); T2 is sent, stored, held.
      t1Held.complete();
      await pumpUntil(
          t, () => tick1() != null && sentOf(writeOfH1).length == 2,
          what: 'T1 answers and T2 is out');
      await settleReal(t, rounds: 6);
      expect(tick1(), isTrue, reason: 'premise: T1 saved');
      expect(untick2(), isNull, reason: "premise: T2's answer is held");
      expect(sentOf(writeOfH1).last.json['completed'], isFalse,
          reason: 'premise: T2 unticks');
      server.tables['habit_logs'] = [doneLog(h2)]; // T2 stored: h1 not done
      expect(listOf(t).isLoading, isTrue, reason: 'premise: still loading');
      expect(pointsSet(), isEmpty, reason: 'premise: the count is owed');

      // 4. The read draws h1 not done; the owed count is paid.
      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: drawn as stored after T2');
      expect(pointsSet(), [20],
          reason: 'the payment counts T1 (confirmed after the read was '
              'asked); corrected when T2 answers');
      expect(habitsAll(), 0,
          reason: 'S-1: h1 has a write out (T2): no habits_all from the '
              'payment, it cannot be taken back');

      // 5. T2 confirms: its own count sets the day right.
      t2Held.complete();
      await pumpUntil(t, () => untick2() != null, what: 'T2 answers');
      await settleReal(t, rounds: 14);
      expect(untick2(), isTrue, reason: 'premise: T2 saved');
      expect(pointsSet(), [20, 10],
          reason: "T2's count: h1 not done, h2 done: 1 of 2");
      expect(habitsAll(), 0, reason: 'never awarded');
      expect(
          reported.where((f) => f.origin.startsWith('LiveHabitNotifier')),
          isEmpty);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        '(vii) PAYMENT WITH A RECOUNT WAITING (QA r1 F3): an owed count is '
        "paid while h2's write is out; h2's write then fails: the owed SET, "
        "then h2's recount after it, from h2's confirmed state", (t) async {
      server.tables['habit_logs'] = []; // neither done
      server.failing = writeOfH2; // h2's write is refused (never stored)
      final w1 = holdNext(writeOfH1);
      final w2 = holdNext(writeOfH2);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isFalse, reason: 'premise');
      expect(drawnOf(t, h2).isCompletedToday, isFalse, reason: 'premise');

      final tick2 = said(notifier(t).toggleComplete(h2));
      final tick1 = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t,
          () => sentOf(writeOfH1).length == 1 && sentOf(writeOfH2).length == 1,
          what: 'both ticks are out');
      server.tables['habit_logs'] = [doneLog(h1)]; // h1 stored; h2 not
      final readHeld = await reloadHeld(t);

      // 1. h1 saves while loading: owed.
      w1.complete();
      await pumpUntil(t, () => tick1() != null, what: 'h1 answers');
      await settleReal(t, rounds: 14);
      expect(tick1(), isTrue, reason: 'premise: h1 saved');
      expect(tick2(), isNull, reason: "premise: h2's write is still out");
      expect(listOf(t).isLoading, isTrue, reason: 'premise: loading');
      expect(pointsSet(), isEmpty, reason: 'premise: owed');

      // 2. The read draws: the owed count is paid, h2's write still out.
      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [10],
          reason: 'the owed count: h1 done, h2 not (as stored): 1 of 2');
      expect(tick2(), isNull, reason: "premise: h2's write is still out");

      // 3. h2's write fails: it was marked by the payment, so the day is
      //    counted again after it, with h2 as it last saved (not done).
      w2.complete();
      await pumpUntil(t, () => tick2() != null, what: 'h2 answers');
      await pumpUntil(t, () => pointsSet().length == 2,
          what: "h2's recount goes out after the payment");
      await settleReal(t, rounds: 14);
      expect(tick2(), isFalse, reason: "premise: h2's write was refused");
      expect(drawnOf(t, h2).isCompletedToday, isFalse,
          reason: 'premise: put back');
      expect(pointsSet(), [10, 10],
          reason: "the owed SET first, then h2's recount from its confirmed "
              'state (last.by >= mark.by; none saved, so as it last saved: '
              'not done): 1 of 2. Without the mark: no recount');
      expect(habitsAll(), 0);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        '(viii) the read FAILS after a save while loading (QA r1 F7a): the '
        'count stays owed; the retry draws and pays it once', (t) async {
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expectMounted(t);

      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'the tick is out');
      storeH1Done();

      // reload(): its read is held, and fails when answered.
      final failedRead = sentOf(habitsReadA).length + 1;
      server.failing = (s) =>
          habitsReadA(s) && sentOf(habitsReadA).indexOf(s) + 1 == failedRead;
      final readHeld = await reloadHeld(t);

      writeHeld.complete();
      await pumpUntil(t, () => tick() != null, what: 'the tick answers');
      await settleReal(t, rounds: 14);
      expect(tick(), isTrue, reason: 'premise: the tick saved');
      expect(listOf(t).isLoading, isTrue, reason: 'premise: saved loading');

      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasError, what: 'the read fails');
      await settleReal(t, rounds: 14);
      expect(pointsSet(), isEmpty,
          reason: 'still owed: the failed read drew nothing, paid nothing');
      expect(habitsAll(), 0);

      // The member retries.
      await notifier(t).reload();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the retry draws');
      await settleReal(t, rounds: 14);
      expect(drawnOf(t, h1).isCompletedToday, isTrue, reason: 'premise');
      expectDayCounted('(viii)');

      // Paid once: a later read pays nothing.
      await notifier(t).reload();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [20], reason: 'no second payment');
      expect(habitsAll(), 1);

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        '(ix) an UNTICK saves while the list loads (done -> not done): the '
        'payment sets the day to 1 of 2, no habits_all', (t) async {
      server.tables['habit_logs'] = [doneLog(h1), doneLog(h2)];
      final writeHeld = holdNext(writeOfH1);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isTrue, reason: 'premise');
      expect(drawnOf(t, h2).isCompletedToday, isTrue, reason: 'premise');

      final untick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => sentOf(writeOfH1).length == 1,
          what: 'the untick is out');
      expect(sentOf(writeOfH1).single.json['completed'], isFalse,
          reason: 'premise: it unticks');
      server.tables['habit_logs'] = [doneLog(h2)]; // stored
      final readHeld = await reloadHeld(t);

      writeHeld.complete();
      await pumpUntil(t, () => untick() != null, what: 'the untick answers');
      await settleReal(t, rounds: 14);
      expect(untick(), isTrue, reason: 'premise: saved');
      expect(listOf(t).isLoading, isTrue, reason: 'premise: saved loading');
      expect(pointsSet(), isEmpty, reason: 'premise: owed');

      readHeld.complete();
      await pumpUntil(t, () => listOf(t).hasValue, what: 'the reload draws');
      await settleReal(t, rounds: 14);
      expect(drawnOf(t, h1).isCompletedToday, isFalse, reason: 'premise');
      expect(pointsSet(), [10],
          reason: 'h1 not done, h2 done: 1 of 2 (base sent nothing and left '
              'the day at 20)');
      expect(habitsAll(), 0, reason: 'no owed save made a habit done');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}
