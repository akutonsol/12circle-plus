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

// Mission 27 · B4c (REVIEW_B4b F1, F2, F3).
//
// F1: B4b put ticks in the member's per-habit queue, but a tick still WAITING
// in a list that is then replaced (A -> B -> A, or `habits_assigned`) was not
// replaced by the new list's newer write: only a waiting VALUE was. After a
// double tap, A -> B -> A, then 5 set, the writes were [9, 5, 0]: the second
// tap (0) stored over the member's newest value (5). Nothing the replaced list
// queued before that tick was reached either. Now the newer write replaces
// every write the replaced list has still waiting (M23 · D-13: replaced
// before it was sent).
//
// F2: an older write of a habit that failed while a newer write of the same
// habit was queued after it (a triple tap, or a value then a tick) still put
// the habit back and said "couldn't save", over the newer write that then
// saved: the screen disagreed with what was stored. D-13's rule ("a newer one
// follows: what it saves is what is said") now covers the whole queue.
//
// F3: OWNER-1 is pinned as it is, not fixed (see the group).
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held
// answer is the one true when the request arrived), as
// m27_b4b_habit_ticks_and_points_test.dart.
// HOW TO SEE IT FAIL: habit_provider.dart from
// cplus-run/mission27/implementations/B4c_habit_ticks/before/.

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
  // each test has its own habit id, so a write a failed test left out cannot
  // hold up the next test's.
  var tests = 0;
  var h1 = 'h1';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    h1 = 'h1-c${++tests}';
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

  /// The first write of the habit fails (answered 500); later ones do not.
  void firstWriteFails() {
    Sent? first;
    server.failing = (s) {
      if (!write(s) || s.json['habit_id'] != h1) return false;
      first ??= s;
      return identical(first, s);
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
  /// behind it in the same list. Returns the hold and the second's answer.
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
  group('B4c · REVIEW_B4b F1: a tick waiting in a replaced list', () {
    testWidgets(
        'THE defect: double tap, A -> B -> A, then 5: the waiting second tick '
        'is not sent after 5 (it was [9, 5, 0])', (t) async {
      final (held, second) = await doubleTap(t);
      final old = notifier(t);
      await aba(t);
      expect(identical(notifier(t), old), isFalse,
          reason: "premise: A's new generation has its own list");
      final five = said(notifier(t).updateValue(h1, 5));
      // FIXR4: the new list's write goes out at once.
      await pumpUntil(t, () => written().length == 2, what: '5 is out');
      stored(5);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [9, 5],
          reason: "THE defect: the gone generation's waiting tick (0) was "
              "sent after the member's newest value (5)");
      expect(second(), isTrue, reason: 'replaced: nothing is said');
      expect(five(), isTrue);
      expect(drawn(t).currentValue, 5, reason: 'what is stored: the newest');
      await done(t);
    });

    testWidgets(
        'THE defect: tick, value 2, tick in the replaced list (A -> B -> A), '
        'then 5: nothing the replaced list has waiting is sent after 5',
        (t) async {
      await mount(t);
      final held = hold(writeOf(9));
      unawaited(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the first tick');
      unawaited(notifier(t).updateValue(h1, 2));
      await settleReal(t, rounds: 4);
      unawaited(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(written(), [9], reason: 'premise: 2, then the tick, wait');
      await aba(t);
      unawaited(notifier(t).updateValue(h1, 5));
      await pumpUntil(t, () => written().length == 2, what: '5 is out');
      stored(5);
      held.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [9, 5],
          reason: 'THE defect: the replaced list wrote 2 and its last tick '
              '(9) after 5');
      expect(drawn(t).currentValue, 5);
      await done(t);
    });

    // M32 M27T · REVIEW_B4c F5: a pin, not a fail-first: B4b already stored
    // 3 here (before/ wrote [9, 0, 3], 3 last), so only the wasted 0 changed.
    testWidgets(
        "pins (habits_assigned): the replaced list's waiting second "
        "tick is not sent; the new list's 3 goes after the first", (t) async {
      final (held, second) = await doubleTap(t);
      final old = notifier(t);
      await habitsAssigned(t);
      expect(identical(notifier(t), old), isFalse,
          reason: 'premise: the notification replaced the list');
      final three = said(notifier(t).updateValue(h1, 3));
      await settleReal(t, rounds: 6);
      expect(written(), [9], reason: 'D-06: 3 waits for the replaced writes');
      stored(3);
      held.complete();
      await pumpUntil(t, () => written().length >= 2, what: '3 after 9');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 3],
          reason: "pins: the replaced list's waiting tick (0) is not sent "
              'before 3: a write the newer one replaced');
      expect(second(), isTrue);
      expect(three(), isTrue);
      expect(drawn(t).currentValue, 3);
      await done(t);
    });

    testWidgets(
        'control: double tap, A -> B -> A, nothing newer: the waiting second '
        'tick is sent after the first (the newest is stored)', (t) async {
      final (held, second) = await doubleTap(t);
      await aba(t);
      stored(0);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second tick');
      await settleReal(t, rounds: 14);
      expect(written(), [9, 0]);
      expect(second(), isTrue);
      expect(drawn(t).isCompletedToday, isFalse);
      await done(t);
    });
  });

  // ── F2 ─────────────────────────────────────────────────────────────────────
  group('B4c · REVIEW_B4b F2: an older write fails while a newer one follows',
      () {
    testWidgets(
        'THE defect: triple tap, the first fails: the habit is not put back '
        'and nothing is said; the newest (done) is shown and stored',
        (t) async {
      firstWriteFails();
      final (held, second) = await doubleTap(t);
      final third = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      expect(drawn(t).isCompletedToday, isTrue, reason: 'premise: shown done');
      held.complete();
      await pumpUntil(t, () => written().length == 3, what: 'all three');
      await settleReal(t, rounds: 10);
      expect(written(), [9, 0, 9]);
      expect(
          reported.where((f) => f.origin == 'LiveHabitNotifier.toggleComplete'),
          hasLength(1),
          reason: 'premise: the first failed');
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'THE defect: the first failure put the habit back '
              '(not done) over the newer ticks that saved (done)');
      expect(second(), isTrue);
      expect(third(), isTrue);
      await done(t);
    });

    testWidgets(
        'THE defect: the first tick fails while the second follows: it '
        'answers true (nothing said); the second decides', (t) async {
      firstWriteFails();
      await mount(t);
      final held = hold(writeOf(9));
      final first = said(notifier(t).toggleComplete(h1));
      await pumpUntil(t, () => written().length == 1, what: 'the first tick');
      final second = said(notifier(t).toggleComplete(h1));
      await settleReal(t, rounds: 4);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 10);
      expect(written(), [9, 0]);
      expect(first(), isTrue,
          reason: 'THE defect: "couldn\'t save" was said for a tap the next '
              'one replaced');
      expect(second(), isTrue);
      expect(drawn(t).isCompletedToday, isFalse, reason: 'the second saved');
      await done(t);
    });

    testWidgets(
        'THE defect: a value fails while a tick of the habit follows: it is '
        'not put back over the tick, and answers true', (t) async {
      firstWriteFails();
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
      expect(two(), isTrue,
          reason: 'THE defect: the older value said "not saved"');
      expect(tick(), isTrue);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'THE defect: the failed 2 put the habit back (0) over the '
              'tick that saved');
      expect(drawn(t).currentValue, 9);
      await done(t);
    });

    testWidgets(
        'control: double tap, the newest fails: it is put back and said '
        '(as before)', (t) async {
      server.failing = writeOf(0);
      final (held, second) = await doubleTap(t);
      held.complete();
      await pumpUntil(t, () => written().length == 2, what: 'the second');
      await settleReal(t, rounds: 10);
      expect(written(), [9, 0]);
      expect(second(), isFalse);
      expect(drawn(t).isCompletedToday, isTrue,
          reason: 'put back to before the second tap: what the first saved');
      await done(t);
    });

    testWidgets(
        'control: a lone value that fails is put back and said (M23 · D-13)',
        (t) async {
      firstWriteFails();
      await mount(t);
      final two = said(notifier(t).updateValue(h1, 2));
      await pumpUntil(t, () => written().length == 1, what: '2');
      await settleReal(t, rounds: 8);
      expect(two(), isFalse);
      expect(drawn(t).currentValue, 0);
      await done(t);
    });
  });

  // ── F3 · OWNER-1 (pinned, not fixed) ───────────────────────────────────────
  group('B4c · REVIEW_B4b F3: OWNER-1 pinned as it is (owner pending)', () {
    // OWNER-1, the "D-05 remainder": a value ALREADY SENT by a gone account
    // generation is not waited for by the new generation's first write of
    // the habit (logHabit has no timeout: waiting could block the new
    // generation for good if the old request never answers; and the pre-M27
    // m26_fixr4_habit_reread_in_place_test pins the new write going out at
    // once). So the two overlap, and if the old one lands last the older
    // value is stored and drawn. This test PINS that as it is today. It is
    // not a fix and not an approved behaviour: when the owner decides
    // OWNER-1, this test is expected to change with the decision.
    testWidgets(
        'OWNER-1 PIN (owner pending): a gone generation\'s value already out '
        "overlaps the new list's 5 and lands last: the older value (1) is "
        'what is stored and drawn', (t) async {
      await mount(t);
      final one = hold(writeOf(1));
      unawaited(notifier(t).updateValue(h1, 1));
      await pumpUntil(t, () => written().length == 1, what: '1 is out');
      await aba(t);
      final fiveHeld = hold(writeOf(5));
      final five = said(notifier(t).updateValue(h1, 5));
      await pumpUntil(t, () => written().length == 2,
          what: "the new list's 5, while the old 1 is out (no wait)");
      stored(5);
      fiveHeld.complete();
      await settleReal(t, rounds: 10);
      expect(five(), isTrue);
      expect(drawn(t).currentValue, 5);
      // The old request is answered last: the server stored 1 last.
      stored(1);
      one.complete();
      await settleReal(t, rounds: 14);
      expect(written(), [1, 5], reason: 'PIN: nothing is sent again');
      expect(drawn(t).currentValue, 1,
          reason: 'PIN (OWNER-1): the older value, stored last, is drawn');
      await done(t);
    });
  });
}
