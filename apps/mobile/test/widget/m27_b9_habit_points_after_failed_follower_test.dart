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

// Mission 27 · B9 · item 1 (REVIEW_B7 F1).
//
// A write of a habit that lands while a newer write of the habit is out or
// waiting counts the day's habits_points (`addHabitPoints` SETS it) from a
// list that draws the newer one as if it had saved: the list still drawn
// (a double tap's second tick), or, once the list was replaced, the member's
// list now drawn (B7's F1). When that newer write is the newest and FAILS,
// nothing counted again: the habit stayed stored done with the day counted
// 0 until the next write crossed. Now the newest failure counts the day
// again, after that count, from the list with the habit as it last saved.
// A lone failure (no count taken while it was out) is still not scored.
//
// One habit, target 9: 20 = done, 0 = not done.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m27_b7_habit_points_and_restore_test.dart. The server's habit_logs table
// is left empty in most tests: every read draws "not done", so a count of
// "done" can only come from what saved, not from a re-read.
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission27/implementations/B9_final_df_fixes/before/.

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
  // The queue of writes is the member's, kept across lists and generations:
  // each test has its own habit id.
  var tests = 0;
  var h1 = 'h1';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    h1 = 'h1-b9-${++tests}';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [
      {
        'id': h1,
        'client_id': memberA,
        'name': 'Walk',
        'target_value': 9,
        'unit': 'times',
        'is_active': true,
      },
    ];
  });
  tearDown(resetFailureSink);

  bool write(Sent s) => s.table == 'habit_logs' && s.method == 'POST';
  bool Function(Sent) writeOf(int value) =>
      (s) => write(s) && s.json['habit_id'] == h1 && s.json['value'] == value;
  List<Object?> written() =>
      [for (final s in server.log.where(write)) s.json['value']];

  /// The day's habits_points A's writes set, in order (one habit: 20 = done).
  List<Object?> pointsSet() => [
        for (final s in server.log)
          if (s.table == 'daily_scores' && s.isWrite && s.who == memberA)
            switch (jsonDecode(s.body)) {
              final List<Object?> l => (l.first as Map)['habits_points'],
              final Map<String, Object?> m => m['habits_points'],
              _ => null,
            },
      ];

  /// What the server holds for A's habit from now on.
  void stored(int value) => server.tables['habit_logs'] = [
        {
          'habit_id': h1,
          'user_id': memberA,
          'logged_date': DateTime.now().toIso8601String().split('T')[0],
          'value': value,
          'completed': value >= 9,
        }
      ];

  /// Every write of the habit numbered [n] (from 1, in the order sent) fails.
  void writesFail(Set<int> n) {
    final seen = <Sent>[];
    server.failing = (s) {
      if (!write(s) || s.json['habit_id'] != h1) return false;
      if (!seen.contains(s)) seen.add(s);
      return n.contains(seen.indexOf(s) + 1);
    };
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
  Habit drawn(WidgetTester t) =>
      live(t).read(liveHabitNotifierProvider).requireValue.single;

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    await settleReal(t, rounds: 10);
  }

  Future<void> habitsAssigned(WidgetTester t) async {
    refreshForNotification('habits_assigned', live(t).invalidate);
    await settleReal(t, rounds: 10);
  }

  /// What [answer] has answered so far (null: nothing yet).
  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  /// A double tap: the first tick (9) is out, held; the second (0) waits
  /// behind it in the same list.
  Future<(Completer<void>, bool? Function())> doubleTap(WidgetTester t) async {
    await mount(t);
    final held = hold(writeOf(9));
    unawaited(notifier(t).toggleComplete(h1));
    await pumpUntil(t, () => written().length == 1, what: 'the first tick');
    final second = said(notifier(t).toggleComplete(h1));
    await settleReal(t, rounds: 4);
    expect(written(), [9], reason: 'premise: the second tick waits (B4b)');
    return (held, second);
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  group('B9 · REVIEW_B7 F1: the newest write fails after the day was counted',
      () {
    testWidgets(
        'THE defect (REVIEW_B7 F1 trace 1, habits_assigned): double tap, the '
        'list replaced, the first lands, the second fails: the day is not '
        'left at 0 for a habit stored done', (t) async {
      writesFail({2});
      final (held, second) = await doubleTap(t);
      await habitsAssigned(t);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: 'premise: the new list read before the tick landed');
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 0]);
      expect(second(), isFalse, reason: 'the newest failed: said');
      expect(pointsSet(), isNotEmpty, reason: 'premise: the tick was counted');
      expect(pointsSet().first, 0,
          reason: 'premise (B7 F1): counted from the list drawn, which drew '
              'the second tick');
      expect(pointsSet().last, 20,
          reason: 'THE defect (REVIEW_B7 F1): the second tick failed, the '
              'first saved done, and the day stayed counted 0');
      await done(t);
    });

    testWidgets(
        'THE defect (trace 1, A -> B -> A): double tap, the first lands after '
        'the switch back, the second fails: the day is counted done',
        (t) async {
      writesFail({2});
      final (held, second) = await doubleTap(t);
      await aba(t);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: "premise: A's new list read before the tick landed");
      stored(9);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 0]);
      expect(second(), isFalse);
      expect(pointsSet(), isNotEmpty, reason: 'premise: the tick was counted');
      expect(pointsSet().last, 20,
          reason: 'THE defect (REVIEW_B7 F1): 0 for a habit stored done');
      await done(t);
    });

    testWidgets(
        "THE defect (REVIEW_B7 F1 trace 2, another list's follower): 9 is "
        "out, the new list's 3 waits for it and fails: the day is counted "
        'done (stored 9)', (t) async {
      writesFail({2});
      await mount(t);
      final held = hold(writeOf(9));
      final nine = said(notifier(t).updateValue(h1, 9));
      await pumpUntil(t, () => written().length == 1, what: '9 is out');
      await habitsAssigned(t);
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 6);
      expect(written(), [9], reason: 'premise: D-06, 3 waits for 9');
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '3 after 9');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 3]);
      expect(nine(), isTrue);
      expect(three(), isFalse, reason: 'the newest failed: said');
      expect(pointsSet(), isNotEmpty, reason: 'premise: 9 crossed: counted');
      expect(pointsSet().first, 0,
          reason: "premise (B7 F1): counted from the new list's 3");
      expect(pointsSet().last, 20,
          reason: 'THE defect (REVIEW_B7 F1): 3 failed, 9 saved done, and '
              'the day stayed counted 0');
      await done(t);
    });

    testWidgets(
        'THE defect (the list still drawn): double tap, the second fails: '
        'the habit is put back done and the day is counted done', (t) async {
      writesFail({2});
      final (held, second) = await doubleTap(t);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 14);
      expect(second(), isFalse);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'premise (B7 F2): put back to what the first saved');
      expect(pointsSet(), isNotEmpty, reason: 'premise: the tick was counted');
      expect(pointsSet().first, 0,
          reason: 'premise: counted from the list as drawn, which drew the '
              'second tick');
      expect(pointsSet().last, 20,
          reason: 'THE defect (REVIEW_B7 F1, the drawn-list path): the card '
              'shows done, the row is done, the day stayed 0');
      await done(t);
    });

    testWidgets(
        'THE defect (a newer write queued after the count): the second tick '
        'is out when the first is counted, the new list taps after it, both '
        'fail: the day is counted done', (t) async {
      writesFail({2, 3});
      final (held, second) = await doubleTap(t);
      final heldSecond = hold(writeOf(0));
      await habitsAssigned(t);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second out');
      await settleReal(t, rounds: 10);
      expect(pointsSet(), [0],
          reason: 'premise: the first counted, from the list drawn');
      final third = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 6);
      expect(written().length, 2, reason: 'premise: it waits (B4b)');
      heldSecond.complete();
      await pumpUntil(t, () => written().length == 3, what: 'the third');
      await settleReal(t, rounds: 14);
      expect(second(), isTrue, reason: 'B4c: a newer one followed');
      expect(third(), isFalse, reason: 'the newest failed: said');
      expect(pointsSet().last, 20,
          reason: 'THE defect: the first saved done; the count taken while '
              'the second was out drew it, and the newest failed');
      await done(t);
    });

    testWidgets(
        'the earlier count is still out when the second tick fails: the day '
        'is counted again only after it (the last SET is done)', (t) async {
      writesFail({2});
      final count = hold(
          (s) => s.table == 'daily_scores' && s.isWrite && s.who == memberA);
      final (held, second) = await doubleTap(t);
      held.complete();
      await pumpUntil(t, () => second() != null, what: 'the second fails');
      await settleReal(t, rounds: 14);
      expect(second(), isFalse, reason: 'premise: the newest failed');
      expect(pointsSet(), [0],
          reason: 'the count again waits for the earlier one: sent before it '
              'was answered, the earlier 0 could land last');
      count.complete();
      await settleReal(t, rounds: 14);
      expect(pointsSet(), [0, 20]);
      await done(t);
    });

    testWidgets(
        'control: double tap, the list replaced, the second SAVES: the day is '
        'counted not done, as stored, and not counted again', (t) async {
      final (held, second) = await doubleTap(t);
      await habitsAssigned(t);
      stored(0);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 14);
      expect(second(), isTrue);
      expect(pointsSet(), [0, 0],
          reason: 'each saved tick counted once; no count after a success');
      await done(t);
    });

    testWidgets(
        'control: a lone tick fails after its list was replaced: nothing is '
        'counted (a write that did not save is not scored, as before)',
        (t) async {
      writesFail({1});
      await mount(t);
      final held = hold(writeOf(9));
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick');
      await habitsAssigned(t);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(tick(), isFalse);
      expect(pointsSet(), isEmpty,
          reason: 'no count was taken while it was out: nothing to correct');
      await done(t);
    });

    testWidgets(
        'THE defect (one series, the list still drawn): 9 saves, counted '
        'from the list drawing the newer 5, and 5 fails: the day is counted '
        'done', (t) async {
      writesFail({2});
      await mount(t);
      final held = hold(writeOf(9));
      final nine = said(notifier(t).updateValue(h1, 9));
      await pumpUntil(t, () => written().length == 1, what: '9 is out');
      final five = said(notifier(t).updateValue(h1, 5));
      await settleReal(t, rounds: 4);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '5');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 5]);
      expect(nine(), isTrue);
      expect(five(), isFalse);
      expect(drawn(t).currentValue, 9, reason: 'what last saved (B7 F2)');
      expect(pointsSet(), isNotEmpty, reason: 'premise: 9 crossed: counted');
      expect(pointsSet().first, 0,
          reason: 'premise: counted from the list drawn, which drew 5');
      expect(pointsSet().last, 20,
          reason: 'THE defect (REVIEW_B7 F1, the drawn-list path): the row is '
              'done (9), the day stayed 0');
      await done(t);
    });
  });
}
