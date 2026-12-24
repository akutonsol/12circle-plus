import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/set_tracker_row.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, signInAs;
import '../support/workout_members_server.dart';

// M18 · workout sweep A1. RM-3 F1 made a set whose save did not go out read
// as NOT done ("never shown as done with no stored row") — but only while the
// session was still opening (the set was held for the bind). Once the session
// is bound, a failed save of a set just ticked left it ticked: the Zone
// counted it, Finish filed it as logged, and `workout_set_logs` has no row.
// A failed completing save now lets the completion go, bound or not; what was
// typed stays, and the set is offered again.
//
// The real screen, the real auth client and the real services; only the
// network is faked (WorkoutMembersServer: a key in `fails` answers 500).
//
// HOW TO SEE IT FAIL: restore
// lib/features/workout/presentation/active_workout_screen.dart from
// cplus-run/mission18/before_copies/workout_a1/.

final _workout =
    WorkoutService().getSampleWorkouts().first; // Full Body Strength
final _set1 = _workout.exercises.first.sets[0];
final _set2 = _workout.exercises.first.sets[1];
final _totalSets = _workout.exercises.fold<int>(0, (n, e) => n + e.sets.length);

void main() {
  late WorkoutMembersServer server;
  late ProviderContainer c;
  late List<AppFailure> failures;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    failures = [];
    setFailureSink(failures.add);
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      memberPrefersMetricProvider.overrideWithValue(true),
    ]);
    c.listen(restoringUserIdProvider, (_, __) {});
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  Future<void> settle(WidgetTester t, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/active-workout', routes: [
      ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
        GoRoute(path: '/home', builder: (_, __) => const Text('home screen')),
        GoRoute(
            path: '/active-workout',
            builder: (_, __) => const ActiveWorkoutScreen()),
      ]),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder logSetOf(int i) => find.descendant(
      of: find.byType(SetTrackerRow).at(i),
      matching: find.bySemanticsLabel('Log set'));

  List<Map<String, Object?>> logsOf(String setId) => [
        for (final r in server.setLogs)
          if (r['set_id'] == setId) r
      ];

  bool? doneInMemory(String setId) =>
      c.read(activeWorkoutProvider)[setId]?['completed'] as bool?;

  /// A opens the Zone on time, warms up and logs set 1: the session is bound
  /// and set 1 has its row.
  Future<String> aBoundWithSet1(WidgetTester t) async {
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    await t.tap(find.textContaining('Warmed Up'));
    await settle(t);
    await t.tap(logSetOf(0));
    await settle(t, 5);
    final sid = c.read(activeWorkoutProvider.notifier).sessionId;
    expect(sid, isNotNull, reason: 'premise: the session is bound');
    expect(logsOf(_set1.id), hasLength(1), reason: 'premise: set 1 is stored');
    expect(doneInMemory(_set1.id), true);
    expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
        findsOneWidget,
        reason: 'premise: one set counted');
    return sid!;
  }

  void setLogsFail() => server.fails
    ..add('PATCH workout_set_logs:$memberA')
    ..add('POST workout_set_logs:$memberA');

  void setLogsRecover() => server.fails
    ..remove('PATCH workout_set_logs:$memberA')
    ..remove('POST workout_set_logs:$memberA');

  group('M18 A1 · a set whose save fails after the session is bound', () {
    testWidgets('is not left reading as done, and is offered again', (t) async {
      await aBoundWithSet1(t);
      setLogsFail();

      await t.tap(logSetOf(1));
      await settle(t, 5);

      expect(logsOf(_set2.id), isEmpty, reason: 'premise: the save failed');
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen._persistSet'),
          reason: 'premise: the failure is recorded');
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'THE defect: the set reads as done with no stored row');
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget,
          reason: 'THE defect: the Zone counted a set that was not saved');
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'the member is told');

      // Offered again: the next tick saves it, once.
      setLogsRecover();
      await t.tap(logSetOf(1));
      await settle(t, 5);
      expect(doneInMemory(_set2.id), true);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true]);
      expect(find.textContaining('Finish Early (2/$_totalSets sets)'),
          findsOneWidget);
      await close(t);
    });

    testWidgets('control: a set that saves stays done, one row', (t) async {
      await aBoundWithSet1(t);
      await t.tap(logSetOf(1));
      await settle(t, 5);
      expect(doneInMemory(_set2.id), true);
      expect(logsOf(_set2.id), hasLength(1));
      expect(failures, isEmpty);
      await close(t);
    });

    testWidgets(
        'review S11-1: a completing save that fails AFTER the set was edited '
        'again does not undo that edit', (t) async {
      // The completing save of set 2 is slow and then refused; meanwhile the
      // member corrects set 2, and the correction is saved (as done). The late
      // failure is of a completion that no longer stands alone: it must not
      // un-tick a set whose stored row says done.
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      server.script.add((
        where: (Asked a) =>
            a.table == 'workout_set_logs' &&
            a.method != 'GET' &&
            '${a.query}${a.body}'.contains(_set2.id),
        outcome: Outcome.refused,
        until: slow,
      ));
      await t.tap(logSetOf(1));
      await settle(t, 3);
      expect(doneInMemory(_set2.id), true, reason: 'premise: ticked');

      await t.tap(find.text('Adjust weight or reps').last);
      await settle(t, 5);
      await t.tap(find.text('Save Correction'));
      await settle(t, 5);
      // Saves of one set are chained (WorkoutService._setSaves), so the
      // correction's save waits behind the held completing save and is sent
      // only once that save has failed.
      expect(logsOf(_set2.id), isEmpty,
          reason: 'premise: the correction is queued behind the held save');

      slow.complete();
      await settle(t, 5);
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen._persistSet'),
          reason: 'premise: the slow completing save failed');
      expect(logsOf(_set2.id).map((r) => r['completed']), [true],
          reason: 'premise: the correction was then stored as done');
      expect(doneInMemory(_set2.id), true,
          reason: 'S11-1: the late failure un-ticked a set stored as done');
      await close(t);
    });

    testWidgets(
        'review S12-1: when the completing save AND the edit queued behind it '
        'both fail, the set is let go', (t) async {
      // As S11-1, but the outage lasts: the correction queued behind the
      // refused completing save is refused too. No save stored the
      // completion, so the set must not stay ticked with no row (WK-A1).
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      server.script.add((
        where: (Asked a) =>
            a.table == 'workout_set_logs' &&
            a.method != 'GET' &&
            '${a.query}${a.body}'.contains(_set2.id),
        outcome: Outcome.refused,
        until: slow,
      ));
      await t.tap(logSetOf(1));
      await settle(t, 3);
      expect(doneInMemory(_set2.id), true, reason: 'premise: ticked');

      await t.tap(find.text('Adjust weight or reps').last);
      await settle(t, 5);
      await t.tap(find.text('Save Correction'));
      await settle(t, 5);
      setLogsFail();

      slow.complete();
      await settle(t, 5);
      expect(
          failures
              .where((f) => f.origin == 'ActiveWorkoutScreen._persistSet')
              .length,
          2,
          reason: 'premise: both saves of set 2 failed');
      expect(logsOf(_set2.id), isEmpty, reason: 'premise: no row stored');
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'S12-1: ticked, counted and filed with no stored row');
      await close(t);
    });

    testWidgets(
        'review S11-7: a failed NOTE save on a stored done set leaves it done',
        (t) async {
      // The note stays editable on a completed set and is saved on its own
      // (not a completing save): its failure must not un-tick the set.
      await aBoundWithSet1(t);
      setLogsFail();
      final row1 = find.byType(SetTrackerRow).at(0);
      await t.tap(find.descendant(
          of: row1, matching: find.byIcon(Icons.notes_outlined)));
      await settle(t, 5);
      final note = find.descendant(
          of: row1,
          matching: find.widgetWithText(TextField, 'Add set note...'));
      expect(note, findsOneWidget, reason: 'premise: the note field is open');
      await t.enterText(note, 'felt easy');
      await t.pump(const Duration(milliseconds: 700)); // the row's debounce
      await settle(t, 5);
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen._persistSet'),
          reason: 'premise: the note save was sent and failed');
      expect(doneInMemory(_set1.id), true,
          reason: 'S11-7: a failed note save un-ticked a stored done set');
      expect(logsOf(_set1.id).map((r) => r['completed']), [true]);
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget);
      await close(t);
    });

    testWidgets(
        'control: a failed save of a CORRECTION to a stored set leaves it done',
        (t) async {
      // Set 1's row is stored as done. A correction whose save fails leaves
      // that row (done) in place, so the set must still read done: only a
      // completing save that fails lets the completion go.
      await aBoundWithSet1(t);
      setLogsFail();
      await t.tap(find.text('Adjust weight or reps').first);
      await settle(t, 5);
      expect(find.text('Save Correction'), findsOneWidget, reason: 'premise');
      await t.tap(find.text('Save Correction'));
      await settle(t, 5);
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen._persistSet'),
          reason: 'premise: the correction save was sent and failed');
      expect(doneInMemory(_set1.id), true,
          reason: 'a stored done set is not un-completed by a failed edit');
      expect(logsOf(_set1.id).map((r) => r['completed']), [true]);
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget);
      await close(t);
    });
  });
}
