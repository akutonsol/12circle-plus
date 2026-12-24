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
    show initTwoMemberSupabase, memberA, memberB, signInAs;
import '../support/workout_members_server.dart';

// M22 · A-04 (M21 area A). WK-FIN-1's "Finish waits for the set saves out"
// held only within one view of the Zone. The saves out were kept by the
// view, and the Zone sits in the bottom-nav shell: leaving it through a tab
// disposes the view, and coming back builds a new one with nothing out. So a
// set ticked on a slow connection, then a trip to Home and back, then
// Finish: the workout was filed and the summary counted the set before its
// save had answered — and when that save then failed, nobody was told (the
// toast belonged to the view that was gone).
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer; `script` holds a set save until released). The
// route shape is the app's: the Zone inside a ShellRoute, left with `go`.
//
// HOW TO SEE IT FAIL: restore
// lib/features/workout/presentation/active_workout_screen.dart and
// lib/features/workout/domain/workout_provider.dart from
// cplus-run/mission22/before_copies/fix1_A04/.

final _workouts = WorkoutService().getSampleWorkouts();
final _workout = _workouts.first; // Full Body Strength
final _other = _workouts[1];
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

  Future<GoRouter> mount(WidgetTester t) async {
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
    return router;
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Future<void> warmUpIfAsked(WidgetTester t) async {
    if (find.textContaining('Warmed Up').evaluate().isNotEmpty) {
      await t.tap(find.textContaining('Warmed Up'));
      await settle(t);
    }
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

  Finder finish() => find.textContaining('Finish Early');

  bool dialogShown() =>
      find.byType(WorkoutCompleteDialog).evaluate().isNotEmpty;

  int setsInSummary(WidgetTester t) => t
      .widget<WorkoutCompleteDialog>(find.byType(WorkoutCompleteDialog))
      .setsLogged;

  /// A opens the Zone, warms up and logs set 1 (stored), then ticks set 2,
  /// whose save the server holds until [until] completes and then answers
  /// [outcome].
  Future<GoRouter> aWithSet2Held(
      WidgetTester t, Completer<void> until, Outcome outcome) async {
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    final router = await mount(t);
    await warmUpIfAsked(t);
    await t.tap(logSetOf(0));
    await settle(t, 5);
    expect(c.read(activeWorkoutProvider.notifier).sessionId, isNotNull,
        reason: 'premise: the session is bound');
    expect(logsOf(_set1.id), hasLength(1), reason: 'premise: set 1 is stored');
    server.script.add((
      where: (Asked a) =>
          a.table == 'workout_set_logs' &&
          a.method != 'GET' &&
          '${a.query}${a.body}'.contains(_set2.id),
      outcome: outcome,
      until: until,
    ));
    await t.tap(logSetOf(1));
    await settle(t, 3);
    expect(doneInMemory(_set2.id), true, reason: 'premise: set 2 ticked');
    return router;
  }

  /// Leaves the Zone through the shell and comes back: the view is rebuilt.
  Future<void> leaveAndReturn(WidgetTester t, GoRouter router) async {
    router.go('/home');
    await settle(t, 20);
    expect(find.text('home screen'), findsOneWidget,
        reason: 'premise: the Zone was left');
    expect(find.byType(ActiveWorkoutScreen), findsNothing,
        reason: 'premise: its view is gone');
    router.go('/active-workout');
    await settle(t, 10);
    await warmUpIfAsked(t);
    expect(find.textContaining('Finish Early (2/$_totalSets sets)'),
        findsOneWidget,
        reason: 'premise: back in the Zone, set 2 still counted');
  }

  group('M22 A-04 · Finish after leaving and re-entering the Zone', () {
    testWidgets(
        'a held save that then succeeds: Finish waits for it, then files '
        'once with the set', (t) async {
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.ok);
      await leaveAndReturn(t, router);

      await t.tap(finish());
      await settle(t, 5);
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: "THE defect: the re-entered Zone's Finish filed the workout "
              "before set 2's save (sent from the view that was left) had "
              'answered');
      expect(dialogShown(), isFalse,
          reason: 'THE defect: the summary was drawn while the save was out');

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true]);
      expect(dialogShown(), isTrue, reason: 'Finish continues once it lands');
      expect(setsInSummary(t), 2);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      expect(failures, isEmpty);
      await close(t);
    });

    testWidgets(
        'a held save that then fails: nothing is filed, the member is told, '
        'and the set is offered again', (t) async {
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.refused);
      await leaveAndReturn(t, router);

      await t.tap(finish());
      await settle(t, 5);
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: 'THE defect: filed before the save had answered');

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id), isEmpty, reason: 'premise: the save failed');
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: 'a workout is not filed with a ticked set that was not '
              'stored');
      expect(dialogShown(), isFalse);
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'THE defect: the failure belonged to the view that was '
              'left, and was never said');
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'the set is offered again');
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget);

      // Pressed again (nothing out now): filed once, with what was stored.
      await t.pump(const Duration(seconds: 5)); // the toast goes
      await settle(t, 3);
      await t.tap(finish());
      await settle(t, 10);
      expect(dialogShown(), isTrue);
      expect(setsInSummary(t), 1);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      await close(t);
    });

    testWidgets(
        'a save that fails while the member is away from the Zone is said, '
        'not swallowed', (t) async {
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.refused);
      router.go('/home');
      await settle(t, 20);
      expect(find.text('home screen'), findsOneWidget);
      expect(find.byType(ActiveWorkoutScreen), findsNothing,
          reason: 'premise: the view that sent the save is gone');

      slow.complete();
      await settle(t, 10);
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'premise: the failed save lets the set go');
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'THE defect: the set was un-ticked silently');
      await close(t);
    });

    testWidgets('Finish pressed twice while it waits after re-entry files once',
        (t) async {
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.ok);
      await leaveAndReturn(t, router);
      final at = t.getCenter(finish());
      await t.tap(finish());
      await t.pump();
      await t.tapAt(at);
      await settle(t, 3);
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: 'THE defect: filed before the save had answered');
      slow.complete();
      await settle(t, 10);
      expect(server.writes(to: 'workout_logs'), hasLength(1),
          reason: 'one workout, one row');
      expect(
          server
              .writes(to: 'workout_sessions')
              .where((w) => w.body.contains('completed'))
              .length,
          lessThanOrEqualTo(1),
          reason: 'the session is completed once');
      expect(setsInSummary(t), 2);
      await close(t);
    });

    testWidgets(
        'after "Leave For Now" and Resume, Finish still waits for the save '
        'sent before leaving', (t) async {
      // Leave For Now resets the sets in memory; the save it left behind is
      // still the workout's (review F-2 of the A-04 fix).
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.ok);
      await t.tap(find.byIcon(Icons.close).first);
      await settle(t, 5);
      await t.tap(find.text('Leave For Now'));
      await settle(t, 20);
      expect(find.text('home screen'), findsOneWidget,
          reason: 'premise: left for now');
      expect(c.read(activeWorkoutProvider), isEmpty,
          reason: 'premise: Leave For Now reset the sets in memory');
      router.go('/active-workout');
      await settle(t, 20);
      await warmUpIfAsked(t);

      await t.tap(finish());
      await settle(t, 5);
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: 'filed while a save sent before leaving was still out');

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true]);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      await close(t);
    });

    testWidgets(
        "a save that fails after the member signed out is not said to the "
        'next one', (t) async {
      // The after-leaving toast keeps the owner check (review F-4).
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.refused);
      router.go('/home');
      await settle(t, 20);
      await t.runAsync(() async {
        await signInAs(memberB);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      });
      await settle(t, 5);
      expect(c.read(restoringUserIdProvider), memberB,
          reason: 'premise: B is signed in');

      slow.complete();
      await settle(t, 10);
      expect(find.textContaining("Couldn't save that set"), findsNothing,
          reason: "A's failed save was said to B");
      await close(t);
    });

    testWidgets(
        "control: another workout's Finish does not wait on the previous "
        "workout's save", (t) async {
      final slow = Completer<void>();
      final router = await aWithSet2Held(t, slow, Outcome.ok);
      router.go('/home');
      await settle(t, 20);
      // The member picks another workout while the first one's save is out.
      c.read(selectedWorkoutProvider.notifier).state = _other;
      router.go('/active-workout');
      await settle(t, 10);
      await warmUpIfAsked(t);
      await t.tap(logSetOf(0));
      await settle(t, 5);
      expect(c.read(activeWorkoutProvider.notifier).sessionId, isNotNull,
          reason: 'premise: the other workout has its own session');

      await t.tap(finish());
      await settle(t, 10);
      expect(dialogShown(), isTrue,
          reason: "the other workout is not held by the first one's save");
      expect(setsInSummary(t), 1);
      expect(
          server
              .writes(to: 'workout_logs')
              .where((w) => w.body.contains(_other.id))
              .length,
          1);
      slow.complete();
      await settle(t, 10);
      await close(t);
    });
  });
}
