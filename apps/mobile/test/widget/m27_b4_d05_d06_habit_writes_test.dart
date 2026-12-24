import 'dart:async';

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

// Mission 27 · B4 · D-05 and D-06 (MISSION26_LEDGER §3, from FIXR4's
// "read in passing").
//
// D-05: a habit value queued behind one that is out (M23 · D-13) was still
// sent by the notifier of A's first generation after A -> B -> A, beside the
// writes of A's new generation's list: the old list's last value could land
// after the new list's newer one.
//
// M27 · B4b (REVIEW_B4 F1): B4 made a gone generation drop its waiting value,
// which lost the member's newest value when nothing newer was set. Now the
// member's writes of each habit are known across generations: a newer write
// in the new generation means the old waiting value is not sent; with nothing
// newer, it is sent (the newest is stored). A value ALREADY OUT before
// A -> B -> A can still overlap the new generation's first write (the "D-05
// remainder"): waiting for it would change what the pre-M27
// m26_fixr4_habit_reread_in_place_test.dart pins (the new list's write goes
// out at once), so that is the owner's to decide.
//
// D-06: a `habits_assigned` notification replaces the notifier (same
// generation) while its value write may be out. The new list's value of that
// habit was sent at once, beside the replaced one's: two writes of one habit
// at a time (M23 · D-13). It now waits for the replaced one's writes of that
// habit, and is sent after them.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m26_fixr4_habit_reread_in_place_test.dart.
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission27/implementations/B4_d03_d06/before/ (D-05, D-06), or
// from cplus-run/mission27/implementations/B4b_habit_writes/before/ (B4b).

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
  // B4b: the queue of writes is the member's, kept across lists and
  // generations: each test has its own habit id, so a write a failed test
  // left out cannot hold up the next test's.
  var tests = 0;
  var h1 = 'h1';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> habit(String name) => {
        'id': h1,
        'client_id': memberA,
        'name': name,
        'target_value': 9,
        'unit': 'times',
        'is_active': true,
      };

  setUp(() {
    h1 = 'h1-${++tests}';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit('Walk')];
  });
  tearDown(resetFailureSink);

  bool write(Sent s) => s.table == 'habit_logs' && s.method == 'POST';
  bool Function(Sent) writeOf(int value) =>
      (s) => write(s) && s.json['value'] == value;
  bool listRead(Sent s) =>
      s.table == 'client_habits' && s.method == 'GET' && s.who == memberA;
  List<Object?> written() =>
      [for (final s in server.log.where(write)) s.json['value']];
  int listReads() => server.log.where(listRead).length;

  /// What the server holds for A's habit from now on.
  void stored(int value) => server.tables['habit_logs'] = [
        {
          'habit_id': h1,
          'user_id': memberA,
          // The history read (90 days) parses it: a done day has a date.
          'logged_date': DateTime.now().toIso8601String().split('T')[0],
          'value': value,
          'completed': value >= 9,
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
  AsyncValue<List<Habit>> state(WidgetTester t) =>
      live(t).read(liveHabitNotifierProvider);
  Habit drawn(WidgetTester t) => state(t).requireValue.single;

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

  /// The coach's `habits_assigned` reaches this device: what the watcher does.
  Future<void> habitsAssigned(WidgetTester t) async {
    refreshForNotification('habits_assigned', live(t).invalidate);
    await settleReal(t, rounds: 10);
  }

  /// A's list has value 1 out (held) and value 2 waiting behind it.
  Future<(LiveHabitNotifier, Completer<void>)> oneOutTwoWaiting(
      WidgetTester t) async {
    await mount(t);
    final old = notifier(t);
    final held = hold(writeOf(1));
    unawaited(old.updateValue(h1, 1));
    await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
    unawaited(old.updateValue(h1, 2));
    await settleReal(t);
    expect(written(), [1], reason: 'premise: 2 waits behind 1 (M23 · D-13)');
    return (old, held);
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  // ── D-05 ───────────────────────────────────────────────────────────────────
  group('D-05: a value waiting when the generation ends', () {
    testWidgets(
        'B4b (REVIEW_B4 F1): A -> B -> A while 1 is out and 2 waits, nothing '
        'newer set: 2 is sent after 1 (the newest is stored); the new list '
        'reads what is stored once', (t) async {
      final (old, held) = await oneOutTwoWaiting(t);
      await aba(t);
      expect(identical(notifier(t), old), isFalse,
          reason: "premise: A's new generation has its own list");
      final reads = listReads();
      stored(2);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [1, 2],
          reason: "REVIEW_B4 F1: the member's newest value (2) was dropped "
              'with the gone generation');
      expect(listReads(), reads + 1,
          reason: 'the new list reads again once, after the old writes');
      expect(drawn(t).currentValue, 2, reason: 'what is stored: the newest');
      await done(t);
    });

    testWidgets(
        "THE defect: the old list's waiting 2 is not sent beside the new "
        "list's own value (5)", (t) async {
      final (_, held) = await oneOutTwoWaiting(t);
      await aba(t);
      final five = hold(writeOf(5));
      bool? saidFive;
      unawaited(notifier(t).updateValue(h1, 5).then((ok) => saidFive = ok));
      // FIXR4 (m26_fixr4_habit_reread_in_place_test): the new list's write
      // goes out at once, beside the old one already out.
      await pumpUntil(t, () => written().length == 2,
          what: "the new list's 5 is out");
      held.complete();
      await settleReal(t, rounds: 12);
      expect(written(), [1, 5],
          reason: "THE defect (D-05): the gone generation's 2 was sent "
              "while the new list's 5 was out");
      stored(5);
      five.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [1, 5]);
      expect(saidFive, isTrue);
      expect(drawn(t).currentValue, 5);
      await done(t);
    });

    testWidgets(
        "B4b: the new list's tick: the old list's waiting 2 is not sent after "
        'it', (t) async {
      final (_, held) = await oneOutTwoWaiting(t);
      await aba(t);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 2,
          what: "the new list's tick (9), at once (FIXR4)");
      stored(9);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [1, 9],
          reason: "the gone generation's 2 was sent after the new list's "
              'tick: the older value stored last');
      expect(drawn(t).isCompletedToday, isTrue);
      await done(t);
    });

    testWidgets(
        'B4b: A -> B -> A twice while 1 is out and 2 waits: each new '
        "generation's value replaces the waiting one; 2 is never sent, and "
        'nothing is left waiting', (t) async {
      final (_, held) = await oneOutTwoWaiting(t);
      await aba(t);
      final five = hold(writeOf(5));
      bool? saidFive;
      unawaited(notifier(t).updateValue(h1, 5).then((ok) => saidFive = ok));
      await pumpUntil(t, () => written().length == 2, what: '5 is out');
      await aba(t);
      bool? saidSeven;
      unawaited(notifier(t).updateValue(h1, 7).then((ok) => saidSeven = ok));
      await pumpUntil(t, () => written().length == 3, what: '7 is out');
      stored(7);
      held.complete();
      five.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [1, 5, 7],
          reason: "the first generation's waiting 2 was sent");
      expect(saidFive, isTrue);
      expect(saidSeven, isTrue);
      expect(drawn(t).currentValue, 7);
      unawaited(notifier(t).updateValue(h1, 8));
      await pumpUntil(t, () => written().length == 4,
          what: '8 at once: nothing is left waiting');
      expect(written(), [1, 5, 7, 8]);
      await settleReal(t, rounds: 8);
      await done(t);
    });

    testWidgets(
        "B4b: by member: B's value of a habit with the same id does not "
        "replace A's waiting value; back as A, A's 2 is sent after 1",
        (t) async {
      server.tables['client_habits'] = [
        habit('Walk'),
        {...habit('Walk'), 'client_id': memberB},
      ];
      final (_, held) = await oneOutTwoWaiting(t);
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      expect(drawn(t).id, h1, reason: "premise: B's own list");
      unawaited(notifier(t).updateValue(h1, 4));
      await pumpUntil(
          t,
          () => server.log
              .any((s) => write(s) && s.who == memberB && s.json['value'] == 4),
          what: "B's 4, while A's 1 is out");
      await switchTo(t, memberA);
      await settleReal(t, rounds: 10);
      stored(2);
      held.complete();
      await settleReal(t, rounds: 14);
      expect([
        for (final s in server.log.where((s) => write(s) && s.who == memberA))
          s.json['value']
      ], [
        1,
        2
      ], reason: "B's write replaced A's newest value (2)");
      await done(t);
    });

    testWidgets('control: no switch: 2 is sent after 1 (M23 · D-13)',
        (t) async {
      final (_, held) = await oneOutTwoWaiting(t);
      held.complete();
      await settleReal(t, rounds: 12);
      expect(written(), [1, 2]);
      await done(t);
    });

    testWidgets('control: A -> B, B stays: 2 is not sent (as before)',
        (t) async {
      final (_, held) = await oneOutTwoWaiting(t);
      await switchTo(t, memberB);
      held.complete();
      await settleReal(t, rounds: 12);
      expect(written(), [1]);
      expect(server.log.where((s) => write(s) && s.who == memberB), isEmpty);
      await done(t);
    });

    testWidgets(
        'control: habits_assigned replaces the list (same generation): its '
        'waiting 2 is still sent, after 1, and the new list reads it',
        (t) async {
      final (old, held) = await oneOutTwoWaiting(t);
      await habitsAssigned(t);
      expect(identical(notifier(t), old), isFalse,
          reason: 'premise: the notification replaced the list');
      stored(2);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [1, 2]);
      expect(drawn(t).currentValue, 2);
      await done(t);
    });
  });

  // ── D-06 ───────────────────────────────────────────────────────────────────
  group('D-06: habits_assigned while a write is out', () {
    testWidgets(
        "THE defect: the replaced list's 1 is out: the new list's 3 is sent "
        'after it, not beside it, and is what the list shows', (t) async {
      await mount(t);
      final held = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      final old = notifier(t);
      await habitsAssigned(t);
      final now = notifier(t);
      expect(identical(now, old), isFalse,
          reason: 'premise: the notification replaced the list');
      expect(state(t).hasValue, isTrue, reason: 'premise: the new list read');
      bool? said;
      unawaited(now.updateValue(h1, 3).then((ok) => said = ok));
      await settleReal(t, rounds: 8);
      expect(written(), [1],
          reason: 'THE defect (D-06, M23 · D-13): two writes of one habit '
              'at a time');
      expect(drawn(t).currentValue, 3, reason: 'shown at once, as before');
      stored(3);
      held.complete();
      await pumpUntil(t, () => written().length == 2,
          what: "the new list's 3, after 1");
      await settleReal(t, rounds: 12);
      expect(written(), [1, 3]);
      expect(said, isTrue, reason: 'the new value saved');
      expect(drawn(t).currentValue, 3);
      await done(t);
    });

    testWidgets(
        'THE defect: a newer value set on the new list while it waits replaces '
        'the waiting one (only the newest is sent)', (t) async {
      await mount(t);
      final held = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      await habitsAssigned(t);
      final now = notifier(t);
      unawaited(now.updateValue(h1, 3));
      unawaited(now.updateValue(h1, 4));
      await settleReal(t, rounds: 8);
      expect(written(), [1], reason: 'THE defect (D-06)');
      stored(4);
      held.complete();
      await pumpUntil(t, () => written().length == 2,
          what: "the new list's newest value");
      await settleReal(t, rounds: 12);
      expect(written(), [1, 4]);
      expect(drawn(t).currentValue, 4);
      await done(t);
    });

    testWidgets(
        "B4b: the replaced list's 1 fails: the new list's 3 is still sent after "
        'it, and nothing is left waiting', (t) async {
      await mount(t);
      // The answer is the one true when the request arrives.
      server.failing = writeOf(1);
      final held = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      await habitsAssigned(t);
      bool? saidThree;
      unawaited(notifier(t).updateValue(h1, 3).then((ok) => saidThree = ok));
      await settleReal(t, rounds: 8);
      expect(written(), [1]);
      stored(3);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '3 after 1');
      await settleReal(t, rounds: 12);
      expect(written(), [1, 3]);
      expect(saidThree, isTrue);
      expect(reported.map((f) => f.origin),
          contains('LiveHabitNotifier.updateValue'),
          reason: "premise: the replaced list's 1 failed");
      unawaited(notifier(t).updateValue(h1, 6));
      await pumpUntil(t, () => written().length == 3, what: '6 at once');
      expect(written(), [1, 3, 6]);
      await settleReal(t, rounds: 8);
      await done(t);
    });

    testWidgets(
        'B4b (REVIEW_B4 F6): habits_assigned twice while 1 is out: the third '
        "list's 4 replaces the second's waiting 3, and a fourth list's value "
        "waits for the third's 4 (the queue keeps the newest's place)",
        (t) async {
      await mount(t);
      final held = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      await habitsAssigned(t);
      bool? saidThree;
      unawaited(notifier(t).updateValue(h1, 3).then((ok) => saidThree = ok));
      await settleReal(t, rounds: 4);
      await habitsAssigned(t);
      final four = hold(writeOf(4));
      unawaited(notifier(t).updateValue(h1, 4));
      await settleReal(t, rounds: 8);
      expect(written(), [1]);
      expect(saidThree, isTrue, reason: '3 is replaced before it was sent');
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '4 after 1');
      await settleReal(t, rounds: 8);
      expect(written(), [1, 4]);
      await habitsAssigned(t);
      unawaited(notifier(t).updateValue(h1, 6));
      await settleReal(t, rounds: 8);
      expect(written(), [1, 4],
          reason: "the fourth list's 6 was sent while the third's 4 was out: "
              "an earlier list's write, once over, took the third's place "
              'in the queue away');
      stored(6);
      four.complete();
      await pumpUntil(t, () => written().length == 3, what: '6 after 4');
      await settleReal(t, rounds: 12);
      expect(written(), [1, 4, 6]);
      expect(drawn(t).currentValue, 6);
      await done(t);
    });

    testWidgets(
        "control: the replaced list's tick is out: it is kept, and the new "
        'list reads again once it lands', (t) async {
      await mount(t);
      final held = hold((s) => write(s) && s.json['completed'] == true);
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the tick is out');
      await habitsAssigned(t);
      expect(drawn(t).isCompletedToday, isFalse,
          reason: 'premise: the new list read before the tick landed');
      final reads = listReads();
      stored(9);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(listReads(), reads + 1);
      expect(drawn(t).isCompletedToday, isTrue, reason: 'the tick is kept');
      expect(reported.map((f) => f.origin),
          isNot(contains('LiveHabitNotifier.reread')));
      await done(t);
    });

    testWidgets(
        'control: no notification: a second value waits for the first '
        '(M23 · D-13, unchanged)', (t) async {
      await mount(t);
      final held = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      unawaited(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 8);
      expect(written(), [1]);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: '3 after 1');
      expect(written(), [1, 3]);
      await settleReal(t, rounds: 8);
      await done(t);
    });

    testWidgets(
        'control: after the replaced list is answered, a value on the new '
        'list is sent at once', (t) async {
      await mount(t);
      final held = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: 'value 1 is out');
      await habitsAssigned(t);
      stored(1);
      held.complete();
      await settleReal(t, rounds: 12);
      unawaited(notifier(t).updateValue(h1, 3));
      await pumpUntil(t, () => written().length == 2, what: '3 at once');
      expect(written(), [1, 3]);
      await settleReal(t, rounds: 8);
      await done(t);
    });
  });
}
