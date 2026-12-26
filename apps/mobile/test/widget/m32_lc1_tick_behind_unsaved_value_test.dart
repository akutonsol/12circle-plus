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

// Mission 32 · LC-1 sibling: a TICK behind an unsaved VALUE (CONTROL).
//
// `toggleComplete` reads the drawn habit (habit_provider.dart
// `newCompleted = !habit.isCompletedToday`), which may show a value of the
// same list that is still out (optimistic). Is that the LC-1 class (a count
// lost, contrary to M18 · CH-1)?
//
// It is not, and these CONTROLS pin why. The drawn habit decides only which
// way the tick goes, which is what the member saw and tapped. A tick that
// saves ALWAYS counts the day (`_scoreSaved` is called with no crossing
// check), from the list as drawn, so a count is never skipped: habits_points
// is SET from the state the tick saved. Both directions:
//   A. nothing stored (h1 not done). Value 10 out (drawn done), refused.
//      The tick behind it reads "done" and UNTICKS (sent: not done, 0); the
//      value is refused (followed: nothing put back or said); the tick
//      saves not done: SET 0 (h1 not, h2 not), nothing awarded. The row
//      holds not done: 0 is true; nothing crossed on the server.
//   B. h1 stored done (9). Value 3 out (drawn not done), refused. The tick
//      reads "not done" and TICKS (sent: done, 9); the value is refused; the
//      tick saves done: SET 10 (h1 done, h2 not) and asks habit_complete for
//      h1 (once a day by the server's dedup key `habit:<id>:<day>`, so the
//      repeat earns nothing twice). The row holds done: 10 is true.
// These pass on c953e46 (+ F4) and with the LC-1 fix: LC-1 changes only how a
// VALUE step measures its crossing; the tick path is untouched.
//
// MOCKED: support/coach_tools_server.dart (real auth; a held answer is the
// one true when the request arrived), as m32_lc1_series_behind_refused_tick_
// test. The fake stores no write: a read draws what `tables` holds.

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

  setUp(() {
    h1 = 'h1-m32lc1s-${++tests}';
    h2 = 'h2-m32lc1s-$tests';
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'client'},
    ];
    server.tables['client_habits'] = [habit(h1, memberA), habit(h2, memberA)];
  });
  tearDown(resetFailureSink);

  bool habitWriteBy(Sent s, String id, String who) =>
      s.table == 'habit_logs' &&
      s.method == 'POST' &&
      s.who == who &&
      s.json['habit_id'] == id;
  bool Function(Sent) writeOf(String id) => (s) => habitWriteBy(s, id, memberA);
  bool scoreWriteA(Sent s) =>
      s.table == 'daily_scores' && s.isWrite && s.who == memberA;

  int numberOf(Sent s, bool Function(Sent) kind) =>
      server.log.where(kind).toList().indexOf(s) + 1;

  List<Sent> sentOf(bool Function(Sent) kind) =>
      server.log.where(kind).toList();

  List<Object?> written(bool Function(Sent) kind) =>
      [for (final s in sentOf(kind)) s.json['value']];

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

  /// What A's award_points calls asked for, in the order sent (`p_action`,
  /// then `:p_ref_id` when there is one).
  List<String> awards() => [
        for (final s in server.log)
          if (s.table == 'award_points' && s.who == memberA)
            [
              s.json['p_action'],
              if (s.json['p_ref_id'] != null) s.json['p_ref_id'],
            ].join(':'),
      ];

  /// A's writes of h1 numbered as given (from 1, in the order sent) are
  /// refused.
  void refuse(Set<int> h1Writes) {
    server.failing = (s) {
      final kind = writeOf(h1);
      return kind(s) && h1Writes.contains(numberOf(s, kind));
    };
  }

  /// h1 is stored done (9) from now on: a read draws it done.
  void storeH1Done() => server.tables['habit_logs'] = [
        {
          'habit_id': h1,
          'user_id': memberA,
          'logged_date': DateTime.now().toIso8601String().split('T')[0],
          'value': 9,
          'completed': true,
        }
      ];

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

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

  bool? Function() said(Future<bool> answer) {
    bool? got;
    unawaited(answer.then((v) => got = v));
    return () => got;
  }

  int reportedFrom(String where) =>
      reported.where((f) => f.origin == 'LiveHabitNotifier.$where').length;

  /// h1's value [value] (write 1) is out, held, and will be refused; a tick
  /// of h1 waits behind it. The value is refused, the tick saves. Checks
  /// every premise; returns what the tick was sent as.
  Future<Sent> tickBehindRefusedValue(WidgetTester t,
      {required bool storedDone, required int value}) async {
    refuse({1});
    if (storedDone) storeH1Done();
    final valueHeld = holdNth(writeOf(h1), 1);
    await mount(t);
    expect(drawnOf(t, h1).isCompletedToday, storedDone,
        reason: 'premise: h1 drawn as stored');

    // 1. The value (write 1) is out, held: drawn optimistically.
    final v = said(notifier(t).updateValue(h1, value));
    await pumpUntil(t, () => written(writeOf(h1)).length == 1,
        what: 'the value is out');
    expect(drawnOf(t, h1).isCompletedToday, value >= 9,
        reason: 'premise: the value is drawn (optimistic)');

    // 2. A tick behind it: it reads the drawn (unsaved) value.
    final tick = said(notifier(t).toggleComplete(h1));
    await settleReal(t, rounds: 4);
    expect(written(writeOf(h1)), [value],
        reason: 'premise: the tick waits behind the value');
    expect(drawnOf(t, h1).isCompletedToday, value < 9,
        reason: 'premise: the tick flips what was drawn');

    // 3. The value is refused (followed by the tick: nothing put back or
    //    said); the tick goes out and saves.
    final valueFailures = reportedFrom('updateValue');
    valueHeld.complete();
    await pumpUntil(t, () => v() != null && tick() != null,
        what: 'the value is refused; the tick answers');
    await settleReal(t, rounds: 10);
    expect(server.failing(sentOf(writeOf(h1)).first), isTrue,
        reason: 'premise: the value was refused');
    expect(v(), isTrue,
        reason: 'premise: the refused value is followed: nothing said');
    expect(reportedFrom('updateValue'), greaterThan(valueFailures),
        reason: "premise: the value's refusal is reported");
    expect(tick(), isTrue, reason: 'premise: the tick saved');
    expect(written(writeOf(h1)).length, 2,
        reason: 'premise: the value then the tick, nothing else of h1');
    final tickSent = sentOf(writeOf(h1)).last;
    expect(server.failing(tickSent), isFalse,
        reason: 'premise: the tick was not refused');
    expect(written(writeOf(h2)), isEmpty,
        reason: 'premise: nothing of h2 is written');
    return tickSent;
  }

  group('M32 · LC-1 sibling: a tick behind an unsaved value', () {
    testWidgets(
        'CONTROL A: nothing stored; value 10 out (drawn done) and refused; '
        'the tick behind it unticks and saves not done: SET 0, no award',
        (t) async {
      final tickSent =
          await tickBehindRefusedValue(t, storedDone: false, value: 10);
      expect(tickSent.json['completed'], isFalse,
          reason: 'the tick read the drawn (unsaved) done and unticked');
      expect(tickSent.json['value'], 0);
      expect(drawnOf(t, h1).isCompletedToday, isFalse);
      expect(pointsSet(), [0],
          reason: 'the saved tick counts the day from what it saved (h1 not '
              'done, h2 not): no count is skipped');
      expect(awards(), isEmpty,
          reason: 'nothing was made done on the server: nothing awarded');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'CONTROL B: h1 stored done; value 3 out (drawn not done) and refused; '
        'the tick behind it ticks and saves done: SET 10, habit_complete',
        (t) async {
      final tickSent =
          await tickBehindRefusedValue(t, storedDone: true, value: 3);
      expect(tickSent.json['completed'], isTrue,
          reason: 'the tick read the drawn (unsaved) not done and ticked');
      expect(tickSent.json['value'], 9);
      expect(drawnOf(t, h1).isCompletedToday, isTrue);
      expect(pointsSet(), [10],
          reason: 'the saved tick counts the day from what it saved (h1 '
              'done, h2 not): no count is skipped');
      expect(awards(), ['habit_complete:$h1'],
          reason: "the tick's award (deduplicated once a day by the server)");

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}
