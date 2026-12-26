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

// Mission 32 · QF8-iv (Mission 31 QA review F8(iv); tests only). Rebuilt in
// Mission 32 · LC-1.
//
// Habit H (h1) is marked by ANOTHER habit's count (G = h2; M31 B9F1-R7,
// `_markOthers`) while H's value series is out. An earlier step of that
// series then SAVES, after the mark, and the series' last step FAILS. The
// recount (`_recount`) must put H in as the NEWER confirmed save left it, not
// as the mark's copy (OD-M28-03, M31 WS-C: `last.by >= mark.by` picks
// `_saved`).
//
// For the two choices to give DIFFERENT habits_points, the newer save must
// change H's done state against the mark's copy WITHOUT taking a count of its
// own (a save that crosses counts, and its count re-marks H with that same
// save, so both choices agree). That is the M28 B9-F1b class "a value that
// saved without a count", built here the way m28_b9f1b_recount_last_saved_test
// builds it: `habits_assigned` replaces list L1 by L2 in the SAME account
// generation while L1's tick of H (done) is out; L2 reads before the tick
// lands and draws H not done; from then on reads fail, so L2 keeps that
// state. L2's series waits behind L1's tick (same generation) and starts from
// L2's drawn habit, because the write ahead is another list's.
//
// LC-1 FIXED THE QUIRK THE FIRST VERSION STOOD ON. The first version started
// the series behind a tick of the SAME list that was still out, so the series
// measured crossing from the tick's optimistic "done" and its step 10 (done)
// took no count. That was the LC-1 lost count (m32_lc1_series_behind_refused_
// tick_test). LC-1 measures a step's crossing from what the list's run last
// SAVED, so in one list and one generation a save that changes H's done
// state always crosses, counts and re-marks H: the two recount choices then
// agree, and the old scenario could no longer tell them apart.
//
// What this version stands on instead: behind ANOTHER list's write, a series
// starts from its own list's drawn habit (unchanged by LC-1, which does not
// widen the basis to another list's or generation's write; WS-C spec C.5 #1).
// Here that drawn habit is L2's read (not done), a state the server held when
// L2 read it, not an unsaved one. If that basis is ever widened to the tick's
// confirmed save, step 3 crosses (done -> not done) and counts, and the
// premise after step 7 (`pointsSet() == [0, 10]`) fails loudly; the scenario
// must then be rebuilt.
//
// Mutants (lead's list): Q1 (`_recount` always uses `mark.saved`) puts H in
// done: SET 20, not 10: killed here (LC-1 run eng_lc1_mut_q1: Actual
// [0, 10, 20] at the THE assertion). T11b (`_markOthers` `by: 1 << 62`): in
// ONE LIST and one generation it is now equivalent (see above: any save after
// the mark that changes H's done state re-marks H with its own `by`). In this
// scenario (two lists, ONE generation) the mark the recount compares is G's
// `_markOthers` one, so T11b picks `mark.saved` too: killed here (run
// eng_lc1_mut_t11b: Actual [0, 10, 20]). No cross-generation scenario is
// built (C.5 #1).
//
// Trace (target 9, two habits: 0 / 10 / 20):
//   1. L1 ticks H (h1 write 1: 9, done), held; it will SAVE.
//   2. `habits_assigned`: L2 reads while the tick is out: H not done. Reads
//      fail from now on.
//   3. L2 updateValue(H, 3): the series waits behind L1's tick.
//   4. the tick saves (c_T): `_saved` = H done. L1 is replaced, so the day is
//      counted from L2 as drawn (H@3 not done, G not): SET 0; that count
//      marks H's series write. Step 3 (write 2) goes out, held.
//   5. L2 ticks G: saves (c_G) and counts from L2 (H@3 not done, G done):
//      SET 10. `_markOthers` marks H's series write: saved = `_saved` = H
//      done (the tick), by = c_G.
//   6. updateValue(H, 5): waits behind step 3.
//   7. step 3 SAVES (c_3 > c_G); measured from L2's drawn "not done" it does
//      not cross: no count (no SET). `_saved` = H@3 not done.
//   8. step 5 (write 3) is refused: H put back to 3, false said; `_recount`:
//      last = (c_3, H@3 not done) >= mark (c_G, H done) -> H not done, G
//      done: SET 10. The server row holds 3 (not done): 10 is true.
//      Q1 (`saved = mark.saved`) -> H done, G done: SET 20.
//
// MOCKED: support/coach_tools_server.dart (real auth; a held answer is the
// one true when the request arrived), as m28_b9f1b_recount_last_saved_test.
// The fake stores no write: a read draws what `tables` holds (habit_logs
// empty: "not done"). "Reads fail" refuses every GET of habit_logs (L2's
// reread keeps the list it drew).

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
    h1 = 'h1-m32q8-${++tests}';
    h2 = 'h2-m32q8-$tests';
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

  /// Once true, every read of habit_logs is refused.
  var readsFail = false;

  /// A's writes of h1 numbered as given (from 1, in the order sent) are
  /// refused, and so is every read of habit_logs once [readsFail].
  void refuse(Set<int> h1Writes) {
    readsFail = false;
    server.failing = (s) {
      final kind = writeOf(h1);
      return (kind(s) && h1Writes.contains(numberOf(s, kind))) ||
          (readsFail && s.table == 'habit_logs' && s.method == 'GET');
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

  /// Failures reported from `LiveHabitNotifier.<where>` (exact origin).
  int reportedFrom(String where) =>
      reported.where((f) => f.origin == 'LiveHabitNotifier.$where').length;

  group('M32 · QF8-iv: a marked value series recounts from the newer save',
      () {
    testWidgets(
        "THE: L1's tick of h1 (done) is out; habits_assigned: L2 draws h1 not "
        "done; L2's series waits behind the tick, which saves; h2 counts on "
        "L2 and marks h1's series (h1 as last saved: done); the series' step 3 "
        'saves after the mark without a count; its last step 5 fails: the '
        'recount puts h1 in as step 3 saved it (not done): SET 10, not 20',
        (t) async {
      refuse({3});
      final tickHeld = holdNth(writeOf(h1), 1);
      final threeHeld = holdNth(writeOf(h1), 2);
      final fiveHeld = holdNth(writeOf(h1), 3);
      await mount(t);
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: nothing stored, h1 drawn not done');
      final l1 = notifier(t);

      // 1. L1's tick of h1 (write 1) is out, held.
      final tick = said(l1.toggleComplete(h1));
      await pumpUntil(t, () => written(writeOf(h1)).length == 1,
          what: "L1's tick of h1 is out");

      // 2. `habits_assigned` replaces L1 by L2 (same account generation),
      //    which reads while the tick is out. Reads fail from now on.
      refreshForNotification('habits_assigned', live(t).invalidate);
      await settleReal(t, rounds: 10);
      final l2 = notifier(t);
      expect(identical(l1, l2), isFalse, reason: 'premise: L1 was replaced');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: L2 read while the tick was out: h1 not done');
      readsFail = true;

      // 3. L2's series of h1 waits behind L1's tick.
      final three = said(l2.updateValue(h1, 3));
      await settleReal(t, rounds: 4);
      expect(written(writeOf(h1)), [9],
          reason: "premise: L2's series waits behind L1's tick");
      expect(drawnOf(t, h1).currentValue, 3, reason: 'premise: drawn 3');

      // 4. The tick saves; L1 is replaced, so the day is counted from L2 as
      //    drawn (h1@3 not done, h2 not done). Step 3 goes out, held.
      tickHeld.complete();
      await pumpUntil(
          t,
          () =>
              tick() != null &&
              written(writeOf(h1)).length == 2 &&
              pointsSet().length == 1,
          what: 'the tick saves and counts; step 3 is out');
      await settleReal(t, rounds: 6);
      expect(tick(), isTrue, reason: "premise: L1's tick saved");
      expect(written(writeOf(h1)), [9, 3],
          reason: 'premise: step 3 (write 2) is out, held');
      expect(pointsSet(), [0],
          reason: "premise: the tick's count drew L2 (h1@3 not done, h2 not)");

      // 5. h2's tick saves on L2 and counts (h1@3 not done, h2 done): the
      //    count marks h1's series write (B9F1-R7) with h1 as last saved:
      //    the tick's done.
      final tick2 = said(l2.toggleComplete(h2));
      await pumpUntil(t, () => tick2() != null, what: "h2's tick");
      await settleReal(t, rounds: 6);
      expect(tick2(), isTrue, reason: "premise: h2's tick saved");
      expect(written(writeOf(h2)), [9],
          reason: "premise: h2 is not held behind h1's writes");
      expect(pointsSet(), [0, 10],
          reason: "premise: h2's count drew h1 not done (3) and h2 done");

      // 6. A newer step while step 3 is out: 5 waits.
      final five = said(l2.updateValue(h1, 5));
      await settleReal(t, rounds: 4);
      expect(five(), isNull, reason: 'premise: 5 waits behind step 3');
      expect(drawnOf(t, h1).currentValue, 5, reason: 'premise: drawn 5');

      // 7. Step 3 SAVES, after the mark, and takes no count of its own (it
      //    does not cross L2's drawn "not done").
      threeHeld.complete();
      await pumpUntil(
          t, () => three() != null && written(writeOf(h1)).length == 3,
          what: 'step 3 saves; step 5 is out');
      await settleReal(t, rounds: 6);
      expect(three(), isTrue, reason: 'premise: step 3 saved (confirmed)');
      expect(written(writeOf(h1)), [9, 3, 5],
          reason: 'premise: step 5 (write 3) is out, held');
      expect(pointsSet(), [0, 10],
          reason: 'premise: step 3 saved WITHOUT a count, so the mark from '
              "h2's count (h1 done, the tick) still stands");
      expect(five(), isNull, reason: 'premise: step 5 is still out');

      // 8. The last step fails: h1 is put back to what last saved (3) and
      //    the day is counted again.
      final valueFailures = reportedFrom('updateValue');
      fiveHeld.complete();
      await pumpUntil(t, () => five() != null, what: 'step 5 fails');
      await pumpUntil(t, () => pointsSet().length == 3, what: 'the recount');
      await settleReal(t, rounds: 10);
      expect(five(), isFalse, reason: 'premise: the failure is said');
      expect(reportedFrom('updateValue'), greaterThan(valueFailures),
          reason: "premise: step 5's refusal is reported");
      expect(drawnOf(t, h1).currentValue, 3,
          reason: 'premise: h1 put back to 3, as step 3 saved it');
      expect(drawnOf(t, h1).isCompletedToday, isFalse,
          reason: 'premise: h1 put back to not done');
      expect(drawnOf(t, h2).isCompletedToday, isTrue,
          reason: 'premise: h2 drawn done');
      expect(written(writeOf(h1)), [9, 3, 5],
          reason: 'premise: no further write of h1');
      expect(pointsSet(), [0, 10, 10],
          reason: 'THE (OD-M28-03, WS-C): the recount puts h1 in as the save '
              'confirmed after the mark left it (step 3: not done) with h2 '
              "done = 10; the mark's copy (h1 done, the tick) would SET 20, "
              'while the server row holds 3 (not done)');

      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}
