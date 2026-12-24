import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:circle_fitness/features/habits/presentation/habit_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FIXR4 · REVIEW_FOLLOW3 F1 and F2.
//
// F1: FOLLOW3 read the habits again after A -> B -> A by REPLACING the
// notifier. One with its own value write out was disposed: it still sent its
// queued value while the new one, with nothing queued, sent at once — two
// writes of one row at a time (M23 · D-13) — and the new one started at the
// spinner. F2: a save that failed with its sheet swiped away reloaded the page's
// list; offline, the loaded list was replaced by "Failed to load habits".
//
// The list is now read again in place: after this notifier's own writes, not
// over a value set meanwhile, and a read that fails keeps what is drawn.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a held answer
// is the one true when the request arrived).
// HOW TO SEE IT FAIL: habit_provider.dart and habit_screen.dart from
// cplus-run/mission26/impl/FIXR4/before/ (logs/FF_all.log).

/// What the base page's button opens.
WidgetBuilder _page = (_) => const Scaffold();

class _App extends StatelessWidget {
  const _App();

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: Consumer(builder: (context, ref, _) {
            ref.watch(liveHabitNotifierProvider);
            return TextButton(
              onPressed: () => Navigator.of(context)
                  .push(MaterialPageRoute<void>(builder: _page)),
              child: const Text('go'),
            );
          }),
        ),
      );
}

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> habit(String name) => {
        'id': 'h1',
        'client_id': memberA,
        'name': name,
        'target_value': 9,
        'unit': 'times',
        'is_active': true,
      };

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    _page = (_) => const Scaffold();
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
  int writes() => server.log.where(write).length;
  int listReads() => server.log.where(listRead).length;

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
      t.element(find.text('go', skipOffstage: false)));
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

  /// The first request [match] names, and only that one.
  bool Function(Sent) once(bool Function(Sent) match) {
    Sent? only;
    return (s) {
      if (!match(s)) return false;
      only ??= s;
      return identical(only, s);
    };
  }

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    await settleReal(t, rounds: 10);
  }

  /// A's value 1 is out, sent by the notifier of A's first generation.
  Future<Completer<void>> oldWriteHeld(WidgetTester t) async {
    await mount(t);
    final held = hold(writeOf(1));
    unawaited(notifier(t).updateValue('h1', 1));
    await pumpUntil(t, () => writes() == 1, what: "the old list's write");
    return held;
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  testWidgets(
      "THE defect: the old write lands while the new list's own write is out: "
      'the list is not replaced, its next value waits, and it reads after',
      (t) async {
    final old = await oldWriteHeld(t);
    await aba(t);
    final second = hold(writeOf(2));
    final now = notifier(t);
    unawaited(now.updateValue('h1', 2));
    await pumpUntil(t, () => writes() == 2, what: "the new list's write");
    final reads = listReads();

    old.complete();
    await settleReal(t, rounds: 12);
    expect(identical(notifier(t), now), isTrue,
        reason: 'THE defect (F1): replaced with its write out');
    expect(listReads(), reads, reason: 'it waits for its own write');
    expect(drawn(t).currentValue, 2);

    unawaited(notifier(t).updateValue('h1', 3));
    await settleReal(t, rounds: 8);
    expect(writes(), 2,
        reason: 'THE defect (F1, D-13): two writes of one habit at once');

    server.tables['habit_logs'] = [
      {'habit_id': 'h1', 'user_id': memberA, 'value': 3, 'completed': false}
    ];
    second.complete();
    await pumpUntil(t, () => writes() == 3 && listReads() > reads,
        what: 'value 3, then the read that waited');
    await settleReal(t, rounds: 10);
    expect(server.log.where(write).last.json['value'], 3);
    expect(listReads(), reads + 1, reason: 'one read, after the last write');
    expect(drawn(t).currentValue, 3);
    await done(t);
  });

  testWidgets(
      "THE defect: the old write lands while the new list's tick is out: the "
      'read waits for it', (t) async {
    final old = await oldWriteHeld(t);
    await aba(t);
    final tick = hold((s) => write(s) && s.json['completed'] == true);
    final now = notifier(t);
    unawaited(now.toggleComplete('h1'));
    await pumpUntil(t, () => writes() == 2, what: 'the tick');
    final reads = listReads();
    old.complete();
    await settleReal(t, rounds: 12);
    expect(identical(notifier(t), now), isTrue,
        reason: 'THE defect (F1): replaced with its tick out');
    expect(listReads(), reads, reason: 'it waits for its own tick');
    expect(drawn(t).isCompletedToday, isTrue);
    server.tables['habit_logs'] = [
      {'habit_id': 'h1', 'user_id': memberA, 'value': 9, 'completed': true}
    ];
    tick.complete();
    await pumpUntil(t, () => listReads() > reads, what: 'the read that waited');
    await settleReal(t, rounds: 10);
    expect(listReads(), reads + 1);
    expect(drawn(t).isCompletedToday, isTrue);
    await done(t);
  });

  testWidgets(
      'a tick made while the list is read again is not undrawn by the '
      'older answer', (t) async {
    final old = await oldWriteHeld(t);
    await aba(t);
    final again = hold(once(listRead));
    final reads = listReads();
    old.complete();
    await pumpUntil(t, () => listReads() == reads + 1,
        what: 'the list being read again');
    expect(state(t).hasValue, isTrue,
        reason: 'THE defect (F1): the list went back to the spinner');
    unawaited(notifier(t).toggleComplete('h1'));
    await pumpUntil(t, () => writes() == 2, what: 'the tick sent');
    server.tables['habit_logs'] = [
      {'habit_id': 'h1', 'user_id': memberA, 'value': 9, 'completed': true}
    ];
    await settleReal(t);
    again.complete();
    await settleReal(t, rounds: 14);
    expect(drawn(t).isCompletedToday, isTrue,
        reason: 'the answer from before the tick undrew it');
    expect(listReads(), reads + 2, reason: 'read once more');
    await done(t);
  });

  testWidgets(
      'THE defect: a value set while the list is read again is not replaced by '
      'the older answer', (t) async {
    final old = await oldWriteHeld(t);
    await aba(t);
    final again = hold(once(listRead));
    final reads = listReads();
    old.complete();
    await pumpUntil(t, () => listReads() == reads + 1,
        what: 'the list being read again');
    expect(state(t).hasValue, isTrue,
        reason: 'THE defect (F1): the list went back to the spinner');
    unawaited(notifier(t).updateValue('h1', 2));
    await pumpUntil(t, () => writes() == 2, what: 'the new value sent');
    server.tables['habit_logs'] = [
      {'habit_id': 'h1', 'user_id': memberA, 'value': 2, 'completed': false}
    ];
    await settleReal(t);
    again.complete();
    await settleReal(t, rounds: 14);
    expect(drawn(t).currentValue, 2,
        reason: 'the answer from before the value replaced it');
    expect(listReads(), reads + 2, reason: 'read once more');
    await done(t);
  });

  testWidgets(
      'THE defect: a read after the old write that fails keeps the list drawn, '
      'recorded', (t) async {
    final old = await oldWriteHeld(t);
    await aba(t);
    final now = notifier(t);
    server.failing = listRead;
    final reads = listReads();
    old.complete();
    await pumpUntil(t, () => listReads() == reads + 1,
        what: 'the list being read again');
    await settleReal(t, rounds: 14);
    expect(state(t).hasError, isFalse,
        reason: 'THE defect: the list became an error');
    expect(identical(notifier(t), now), isTrue);
    expect(drawn(t).name, 'Walk');
    expect(reported.map((f) => f.origin), contains('LiveHabitNotifier.reread'));
    await done(t);
  });

  /// A's new generation has its first read out (it will answer 'Walk', or
  /// fail); the old write lands and the list is read again, as 'Stroll'.
  Future<Completer<void>> firstReadOutrun(WidgetTester t,
      {bool fails = false}) async {
    final old = await oldWriteHeld(t);
    await switchTo(t, memberB);
    final match = once(listRead);
    final first = hold(match);
    if (fails) server.failing = match;
    await switchTo(t, memberA);
    await settleReal(t, rounds: 10);
    expect(state(t).isLoading, isTrue, reason: 'premise');
    server.failing = (_) => false;
    server.tables['client_habits'] = [habit('Stroll')];
    old.complete();
    await pumpUntil(t, () => state(t).hasValue, what: 'the newer read');
    expect(drawn(t).name, 'Stroll', reason: 'premise');
    return first;
  }

  for (final fails in [false, true]) {
    testWidgets(
        'an older first read that ${fails ? 'then fails' : 'answers last'} '
        'does not replace the newer list', (t) async {
      final first = await firstReadOutrun(t, fails: fails);
      first.complete();
      await settleReal(t, rounds: 10);
      expect(state(t).hasError, isFalse);
      expect(drawn(t).name, 'Stroll');
      await done(t);
    });
  }

  // ── F2 · a failed add ──────────────────────────────────────────────────────
  group('a failed add with the sheet swiped away', () {
    bool insert(Sent s) => s.table == 'client_habits' && s.method == 'POST';

    Future<Completer<void>> saveOut(WidgetTester t) async {
      _page = (_) => const HabitScreen();
      await mount(t);
      await t.tap(find.text('go'));
      await settleReal(t, rounds: 10);
      await t.tap(find.text('Add').first);
      await settleReal(t, rounds: 10);
      await t.enterText(
          find.widgetWithText(TextField, 'e.g. Morning Walk'), 'Stretch');
      await t.pump();
      server.failing = insert;
      final held = hold(insert);
      final save = find.byType(FilledButton).evaluate().isNotEmpty
          ? find.byType(FilledButton).last
          : find.byType(ElevatedButton).last;
      await t.ensureVisible(save);
      await t.pump();
      await t.tap(save);
      await pumpUntil(t, () => server.log.any(insert), what: 'the save is out');
      // Swiped away: the barrier above the sheet.
      await t.tapAt(const Offset(10, 10));
      await settleReal(t, rounds: 10);
      expect(find.text('e.g. Morning Walk'), findsNothing, reason: 'premise');
      expect(find.text('Walk'), findsOneWidget, reason: 'premise: the list');
      return held;
    }

    Future<void> answer(WidgetTester t, Completer<void> held) async {
      held.complete();
      await pumpUntil(
          t, () => reported.any((f) => f.origin == 'AddHabitSheet.save'),
          what: 'the failed save');
      await settleReal(t, rounds: 12);
    }

    testWidgets('THE defect: offline, the list drawn stays', (t) async {
      final held = await saveOut(t);
      server.failing = (s) => s.table == 'client_habits';
      final reads = listReads();
      await answer(t, held);
      expect(listReads(), reads + 1, reason: 'premise: it was read again');
      expect(find.text('Failed to load habits'), findsNothing,
          reason: 'THE defect (F2): the loaded list became an error');
      expect(find.text('Walk'), findsOneWidget);
      await done(t);
    });

    testWidgets('control: the read answers: what is stored is drawn',
        (t) async {
      final held = await saveOut(t);
      server.tables['client_habits'] = [habit('Stroll')];
      final reads = listReads();
      await answer(t, held);
      expect(listReads(), reads + 1);
      expect(find.text('Stroll'), findsOneWidget);
      await done(t);
    });
  });
}
