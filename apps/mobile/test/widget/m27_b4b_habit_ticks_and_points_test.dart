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

// Mission 27 · B4b · REVIEW_B4 F8 (two items B4 saw and left).
//
// Ticks: `toggleComplete` was not queued behind the value writes of the same
// habit (M23 · D-13 queued values only), within one list or across a replaced
// one: a tick and a value of one habit could be out at once, and whichever
// answered last was stored. A tick now goes in the same per-member, per-habit
// queue as values: after what is out or waiting in the same account
// generation, and a value set after it goes after it (across generations see
// m27_b4_d05_d06_habit_writes_test.dart).
//
// Points: a write that landed after its list was replaced (`habits_assigned`,
// or A -> B -> A) set the day's habits_points (`addHabitPoints` SETS it) from
// the replaced list as it was, and could lower the count the list now drawn
// had set. It now counts from the member's list as it is now, with the change
// that landed.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m27_b4_d05_d06_habit_writes_test.dart.
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission27/implementations/B4b_habit_writes/before/.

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
  // each test has its own habit ids, so a write a failed test left out
  // cannot hold up the next test's.
  var tests = 0;
  var h1 = 'h1', h2 = 'h2', h3 = 'h3';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> habit(String id, String name, int target) => {
        'id': id,
        'client_id': memberA,
        'name': name,
        'target_value': target,
        'unit': 'times',
        'is_active': true,
      };

  setUp(() {
    tests++;
    (h1, h2, h3) = ('h1-$tests', 'h2-$tests', 'h3-$tests');
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, 'Walk', 9)];
  });
  tearDown(resetFailureSink);

  bool write(Sent s) => s.table == 'habit_logs' && s.method == 'POST';
  bool writeOf(Sent s, String id, int value) =>
      write(s) && s.json['habit_id'] == id && s.json['value'] == value;
  List<Object?> written() =>
      [for (final s in server.log.where(write)) s.json['value']];
  List<String> writtenIds() =>
      [for (final s in server.log.where(write)) s.json['habit_id'] as String];

  /// The day's habits_points A's writes set, in order.
  List<Object?> pointsSet() => [
        for (final s in server.log)
          if (s.table == 'daily_scores' && s.isWrite && s.who == memberA)
            switch (jsonDecode(s.body)) {
              final List<Object?> l => (l.first as Map)['habits_points'],
              final Map<String, Object?> m => m['habits_points'],
              _ => null,
            },
      ];

  /// What the server holds for A's habits from now on: [done] are done.
  void stored(Map<String, int> values, {Set<String> done = const {}}) =>
      server.tables['habit_logs'] = [
        for (final MapEntry(:key, :value) in values.entries)
          {
            'habit_id': key,
            'user_id': memberA,
            'logged_date': DateTime.now().toIso8601String().split('T')[0],
            'value': value,
            'completed': done.contains(key),
          }
      ];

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
  List<Habit> drawn(WidgetTester t) =>
      live(t).read(liveHabitNotifierProvider).requireValue;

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

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  // ── Ticks in the habit's queue ─────────────────────────────────────────────
  group('B4b · F8: a tick goes in the habit queue', () {
    testWidgets(
        'THE defect: a tick while a value of the same habit is out is sent '
        'after it, not beside it', (t) async {
      await mount(t);
      final held = hold((s) => writeOf(s, h1, 1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      bool? said;
      unawaited(notifier(t).toggleComplete(h1).then((ok) => said = ok));
      await settleReal(t, rounds: 8);
      expect(written(), [1],
          reason: 'THE defect: the tick (9) was sent while 1 was out');
      expect(drawn(t).single.isCompletedToday, isTrue,
          reason: 'the tick is shown at once, as before');
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the tick after 1');
      await settleReal(t, rounds: 8);
      expect(written(), [1, 9]);
      expect(said, isTrue);
      await done(t);
    });

    testWidgets(
        'THE defect: a value set while a tick of the same habit is out is '
        'sent after it', (t) async {
      await mount(t);
      final held = hold((s) => writeOf(s, h1, 9));
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick is out');
      bool? said;
      unawaited(notifier(t).updateValue(h1, 3).then((ok) => said = ok));
      await settleReal(t, rounds: 8);
      expect(written(), [9],
          reason: 'THE defect: 3 was sent while the tick was out');
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '3 after the tick');
      await settleReal(t, rounds: 8);
      expect(written(), [9, 3]);
      expect(said, isTrue);
      await done(t);
    });

    testWidgets(
        'a value set after a waiting tick goes after the tick, not with the '
        'value before it (the newest last)', (t) async {
      await mount(t);
      final held = hold((s) => writeOf(s, h1, 1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      unawaited(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      unawaited(notifier(t).updateValue(h1, 5));
      await settleReal(t, rounds: 6);
      expect(written(), [1]);
      held.complete();
      await pumpUntil(t, () => written().length == 3, what: 'the tick, then 5');
      await settleReal(t, rounds: 8);
      expect(written(), [1, 9, 5]);
      await done(t);
    });

    testWidgets(
        "THE defect: the replaced list's tick is out (habits_assigned): the new "
        "list's value is sent after it", (t) async {
      await mount(t);
      final held = hold((s) => writeOf(s, h1, 9));
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick is out');
      final old = notifier(t);
      await habitsAssigned(t);
      expect(identical(notifier(t), old), isFalse,
          reason: 'premise: the notification replaced the list');
      unawaited(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 8);
      expect(written(), [9],
          reason: "THE defect: the new list's 3 was sent while the replaced "
              "list's tick was out");
      stored({h1: 3});
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '3 after the tick');
      await settleReal(t, rounds: 12);
      expect(written(), [9, 3]);
      expect(drawn(t).single.currentValue, 3);
      await done(t);
    });

    testWidgets(
        'a read in place asked while a value waits behind a tick is drawn '
        'only once that value is answered (FIXR4: it waits for the writes)',
        (t) async {
      await mount(t);
      final one = hold((s) => writeOf(s, h1, 1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      unawaited(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      final five = hold((s) => writeOf(s, h1, 5));
      unawaited(notifier(t).updateValue(h1, 5));
      await settleReal(t, rounds: 4);
      unawaited(notifier(t).rereadInPlace());
      stored({h1: 9}, done: {h1});
      one.complete();
      await pumpUntil(t, () => written().length == 3,
          what: 'the tick, then 5 (held)');
      await settleReal(t, rounds: 10);
      expect(written(), [1, 9, 5]);
      expect(drawn(t).single.currentValue, 5,
          reason: 'the read waits while 5 is out: it was drawn over 5 with '
              'the tick it read (9)');
      stored({h1: 5});
      five.complete();
      await settleReal(t, rounds: 12);
      expect(drawn(t).single.currentValue, 5, reason: 'what is stored');
      await done(t);
    });

    testWidgets(
        'a tick waiting when B signs in is not sent (as a waiting value is '
        'not)', (t) async {
      await mount(t);
      final held = hold((s) => writeOf(s, h1, 1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      bool? said;
      unawaited(notifier(t).toggleComplete(h1).then((ok) => said = ok));
      await settleReal(t, rounds: 4);
      await switchTo(t, memberB);
      held.complete();
      await settleReal(t, rounds: 12);
      expect(written(), [1], reason: "A's tick was sent as B");
      expect(server.log.where((s) => s.isWrite && s.who == memberB), isEmpty);
      expect(said, isTrue, reason: 'nothing was sent, or is said');
      await done(t);
    });

    testWidgets('control: a tick of another habit is not queued', (t) async {
      server.tables['client_habits'] = [
        habit(h1, 'Walk', 9),
        habit(h2, 'Read', 1),
      ];
      await mount(t);
      final held = hold((s) => writeOf(s, h1, 9));
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick is out');
      unawaited(notifier(t).toggleComplete(h2));
      await pumpUntil(t, () => written().length == 2,
          what: "h2's tick at once");
      expect(writtenIds(), [h1, h2]);
      held.complete();
      await settleReal(t, rounds: 8);
      await done(t);
    });

    testWidgets(
        'control: no other write of the habit: a tick is sent at once and '
        'saved', (t) async {
      await mount(t);
      bool? said;
      unawaited(notifier(t).toggleComplete(h1).then((ok) => said = ok));
      await pumpUntil(t, () => written().length == 1, what: 'the tick');
      await settleReal(t, rounds: 6);
      expect(written(), [9]);
      expect(said, isTrue);
      await done(t);
    });
  });

  // ── Points from a replaced list ────────────────────────────────────────────
  group('B4b · F8: points counted after the list was replaced', () {
    void threeHabits() => server.tables['client_habits'] = [
          habit(h1, 'Walk', 1),
          habit(h2, 'Read', 1),
          habit(h3, 'Stretch', 1),
        ];

    Future<void> newListTicksTwo(WidgetTester t) async {
      expect(drawn(t).where((h) => h.isCompletedToday), isEmpty,
          reason: 'premise: the new list read before the old tick landed');
      await notifierTick(t, h2);
      await notifierTick(t, h3);
      expect(pointsSet().last, 13,
          reason: 'premise: the new list set 2 of 3 done (13)');
    }

    for (final (name, replace) in [
      ('A -> B -> A', aba),
      ('habits_assigned', habitsAssigned),
    ]) {
      testWidgets(
          "THE defect ($name): the replaced list's tick lands after the new "
          "list set 2 of 3: the count is the member's list now with it (3 "
          'of 3), not the replaced list (1 of 3)', (t) async {
        threeHabits();
        await mount(t);
        final held = hold((s) => writeOf(s, h1, 1));
        unawaited(notifier(t).toggleComplete(h1));
        await pumpUntil(t, () => written().length == 1,
            what: "the old list's tick is out");
        final old = notifier(t);
        await replace(t);
        expect(identical(notifier(t), old), isFalse, reason: 'premise');
        await newListTicksTwo(t);
        stored({h1: 1, h2: 1, h3: 1}, done: {h1, h2, h3});
        final before = pointsSet().length;
        held.complete();
        await pumpUntil(t, () => pointsSet().length > before,
            what: "the old tick's count");
        await settleReal(t, rounds: 12);
        expect(pointsSet().sublist(before), [20],
            reason: "THE defect: the replaced list's own count (1 of 3 = 7) "
                'lowered the 13 the new list had set');
        expect(drawn(t).where((h) => h.isCompletedToday).length, 3,
            reason: 'the new list reads what is stored');
        await done(t);
      });
    }

    testWidgets('control: no replacement: the list counts its own ticks',
        (t) async {
      threeHabits();
      await mount(t);
      await notifierTick(t, h1);
      await notifierTick(t, h2);
      expect(pointsSet(), [7, 13]);
      await done(t);
    });
  });
}

/// Ticks [id] on the list drawn now and waits for its count.
Future<void> notifierTick(WidgetTester t, String id) async {
  final c = ProviderScope.containerOf(
      t.element(find.text('habits', skipOffstage: false)));
  final ok = c.read(liveHabitNotifierProvider.notifier).toggleComplete(id);
  bool? said;
  unawaited(ok.then((v) => said = v));
  await pumpUntil(t, () => said != null, what: 'the tick of $id');
  await settleReal(t, rounds: 6);
  expect(said, isTrue);
}
