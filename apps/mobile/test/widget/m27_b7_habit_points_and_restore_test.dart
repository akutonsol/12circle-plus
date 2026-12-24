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

// Mission 27 · B7 · item H (REVIEW_B4c F1, F2).
//
// F1: a tick (or value) that landed after its list was replaced counted the
// day's habits_points (`addHabitPoints` SETS it) from the member's list now
// drawn with the landed habit FORCED to its own "done", even when a newer
// write of the habit followed it (the replaced list's waiting write was
// superseded by the new list's value, or the new list's value had already
// gone out). The count stayed "done" while the newer write stored "not
// done". Now, when a newer write follows, the list as drawn (which shows the
// newer one) is counted, as a list still drawn already counts itself.
//
// F2: the newest write of a habit that failed put the habit back to the
// screen as it was before ITS tap, which can show an older tap (or value)
// that itself never saved: a double tap offline left the habit drawn done,
// stored not done. Now it is put back to what the list's queue of writes of
// the habit last saved (M23 · D-13's "what last saved", across the queue).
// Only the existing sentence (false -> "couldn't save") is used.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m27_b4c_habit_queue_supersede_and_failure_test.dart.
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission27/implementations/B7_test_reliability/before/.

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
    h1 = 'h1-b7-${++tests}';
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

  // ── F1 ─────────────────────────────────────────────────────────────────────
  group('B7 · REVIEW_B4c F1: the count after a superseded write', () {
    testWidgets(
        "THE defect (habits_assigned): double tap, the new list's 3: "
        'habits_points is not left "done" (stored 3, not done)', (t) async {
      final (held, second) = await doubleTap(t);
      await habitsAssigned(t);
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 6);
      stored(3);
      held.complete();
      await pumpUntil(t, () => written().length >= 2, what: '3 after 9');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 3], reason: 'premise: B4c (the 0 is superseded)');
      expect(second(), isTrue);
      expect(three(), isTrue);
      expect(drawn(t).isCompletedToday, isFalse, reason: 'premise: stored 3');
      expect(pointsSet(), isNotEmpty, reason: 'premise: the tick was counted');
      expect(pointsSet().last, 0,
          reason: 'THE defect (REVIEW_B4c F1): the landed tick forced its own '
              '"done" into the new list\'s count (20) while the newer write '
              'stored 3, not done');
      await done(t);
    });

    testWidgets(
        'THE defect (A -> B -> A): double tap, then 5 out at once: '
        'habits_points is not left "done" (stored 5, not done)', (t) async {
      final (held, second) = await doubleTap(t);
      await aba(t);
      final five = said(notifier(t).updateValue(h1, 5));
      await pumpUntil(t, () => written().length == 2, what: '5 is out');
      stored(5);
      await settleReal(t, rounds: 6);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [9, 5], reason: 'premise: B4c');
      expect(second(), isTrue);
      expect(five(), isTrue);
      expect(drawn(t).currentValue, 5, reason: 'premise');
      expect(pointsSet(), isNotEmpty, reason: 'premise: the tick was counted');
      expect(pointsSet().last, 0,
          reason: 'THE defect (REVIEW_B4c F1): 20 for a habit stored at 5');
      await done(t);
    });

    testWidgets(
        "THE defect (B4b's value analog): a value waiting behind the out "
        "tick is superseded by the new list's 3: habits_points is not left "
        '"done"', (t) async {
      await mount(t);
      final held = hold(writeOf(9));
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick');
      final four = said(notifier(t).updateValue(h1, 4));
      await settleReal(t, rounds: 4);
      expect(written(), [9], reason: 'premise: 4 waits behind the tick');
      await habitsAssigned(t);
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 6);
      stored(3);
      held.complete();
      await pumpUntil(t, () => written().length >= 2, what: '3 after 9');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 3], reason: 'premise: 4 is superseded (B4b)');
      expect(four(), isTrue);
      expect(three(), isTrue);
      expect(pointsSet().last, 0,
          reason: 'THE defect (REVIEW_B4c F1, B4b analog): 20 for a habit '
              'stored at 3');
      await done(t);
    });

    testWidgets(
        "THE defect (a value): 9 is out, the new list's 3 follows it: when 9 "
        'lands, habits_points is not left "done"', (t) async {
      await mount(t);
      final held = hold(writeOf(9));
      final nine = said(notifier(t).updateValue(h1, 9));
      await pumpUntil(t, () => written().length == 1, what: '9 is out');
      await habitsAssigned(t);
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 6);
      expect(written(), [9], reason: 'premise: D-06, 3 waits for 9');
      stored(3);
      held.complete();
      await pumpUntil(t, () => written().length >= 2, what: '3 after 9');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 3]);
      expect(nine(), isTrue);
      expect(three(), isTrue);
      expect(pointsSet(), isNotEmpty, reason: 'premise: 9 crossed: counted');
      expect(pointsSet().last, 0,
          reason: 'THE defect (REVIEW_B4c F1): the landed 9 forced "done" '
              "into the new list's count while 3 (not done) followed");
      await done(t);
    });

    testWidgets(
        'control: a lone tick lands after its list was replaced, nothing '
        'newer: it is counted done (REVIEW_B4 F8, as before)', (t) async {
      await mount(t);
      final held = hold(writeOf(9));
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick');
      await habitsAssigned(t);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: 'premise: the new list read before the tick landed');
      stored(9);
      held.complete();
      await pumpUntil(t, () => pointsSet().isNotEmpty, what: 'the count');
      await settleReal(t, rounds: 10);
      expect(tick(), isTrue);
      expect(written(), [9]);
      expect(pointsSet().last, 20,
          reason: 'the tick that landed done, with nothing after it, counts');
      await done(t);
    });
  });

  // ── F2 ─────────────────────────────────────────────────────────────────────
  group('B7 · REVIEW_B4c F2: the newest failure is put back to what saved', () {
    testWidgets(
        'THE defect: double tap offline (both fail): the habit is put back '
        'to not done, as stored; the second says "couldn\'t save"', (t) async {
      writesFail({1, 2});
      final (held, second) = await doubleTap(t);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 10);
      expect(written(), [9, 0]);
      expect(second(), isFalse, reason: 'the newest failed: said');
      expect(drawn(t).isCompletedToday, isFalse,
          reason: 'THE defect (REVIEW_B4c F2): put back to before the second '
              "tap, which showed the first tap's done; nothing was saved");
      expect(drawn(t).currentValue, 0);
      await done(t);
    });

    testWidgets(
        'THE defect: the first tick saves, the second and third fail: put '
        'back to what the first saved (done)', (t) async {
      writesFail({2, 3});
      final (held, second) = await doubleTap(t);
      final third = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      held.complete();
      await pumpUntil(t, () => written().length == 3, what: 'all three');
      await settleReal(t, rounds: 10);
      expect(written(), [9, 0, 9]);
      expect(second(), isTrue, reason: 'B4c: a newer one followed');
      expect(third(), isFalse);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'THE defect (REVIEW_B4c F2): put back to the second '
              "tap's not done, which never saved; the first saved done");
      await done(t);
    });

    testWidgets(
        'THE defect: a value fails, then a tick of the habit fails: put back '
        'to before the value (0), not to the value that never saved',
        (t) async {
      writesFail({1, 2});
      await mount(t);
      final held = hold(writeOf(2));
      final two = said(notifier(t).updateValue(h1, 2));
      await pumpUntil(t, () => written().length == 1, what: '2 is out');
      final tick = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the tick');
      await settleReal(t, rounds: 10);
      expect(written(), [2, 9]);
      expect(two(), isTrue);
      expect(tick(), isFalse);
      expect(drawn(t).currentValue, 0,
          reason: 'THE defect (REVIEW_B4c F2): put back to 2, never saved');
      expect(drawn(t).isCompletedToday, isFalse);
      await done(t);
    });

    testWidgets(
        'THE defect: a tick fails, then a value fails: put back to before '
        'the tick (not done), not to the tick that never saved', (t) async {
      writesFail({1, 2});
      await mount(t);
      final held = hold(writeOf(9));
      final tick = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick');
      final four = said(notifier(t).updateValue(h1, 4));
      await settleReal(t, rounds: 4);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '4');
      await settleReal(t, rounds: 10);
      expect(written(), [9, 4]);
      expect(tick(), isTrue);
      expect(four(), isFalse);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: "THE defect (REVIEW_B4c F2): put back to the tick's done, "
              'never saved');
      expect(drawn(t).currentValue, 0);
      await done(t);
    });

    testWidgets(
        'control: in one series, 2 saves and the newer 5 fails: put back to '
        '2 (M23 · D-13, as before)', (t) async {
      writesFail({2});
      await mount(t);
      final held = hold(writeOf(2));
      final two = said(notifier(t).updateValue(h1, 2));
      await pumpUntil(t, () => written().length == 1, what: '2 is out');
      final five = said(notifier(t).updateValue(h1, 5));
      await settleReal(t, rounds: 4);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '5');
      await settleReal(t, rounds: 10);
      expect(written(), [2, 5]);
      expect(two(), isTrue);
      expect(five(), isFalse);
      expect(drawn(t).currentValue, 2, reason: 'what last saved');
      await done(t);
    });

    testWidgets(
        'control: the first tick saves, the second fails: put back to done '
        '(what the first saved, as before)', (t) async {
      writesFail({2});
      final (held, second) = await doubleTap(t);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 10);
      expect(second(), isFalse);
      expect(drawn(t).isCompletedToday, isTrue);
      await done(t);
    });
  });
}
