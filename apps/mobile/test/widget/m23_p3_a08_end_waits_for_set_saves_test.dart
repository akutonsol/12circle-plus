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

// M23 · P3 · A-08, category-1 part only (M21 area A). "End Workout" abandoned
// the session at once, with a set save still out: the session was closed
// before the set it was saving had answered. End now waits for the set saves
// out (the same bounded wait Finish uses, WK-FIN-1 / R-1) before it sends the
// abandon. The End dialog's wording is the owner's and is not changed here.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer, as the M22 A-04 tests use it; `script` holds a set
// save until released).
//
// HOW TO SEE IT FAIL: remove the `await _setSavesSettled()` before
// `abandonSession` in `_endWorkout`
// (lib/features/workout/presentation/active_workout_screen.dart).

final _workout = WorkoutService().getSampleWorkouts().first;
final _set1 = _workout.exercises.first.sets[0];
final _set2 = _workout.exercises.first.sets[1];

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

  List<Asked> abandons() => [
        for (final w in server.writes(to: 'workout_sessions'))
          if (w.body.contains('abandoned')) w
      ];

  /// Index in [WorkoutMembersServer.asked] of the first request [where]
  /// picks, or -1.
  int firstAsked(bool Function(Asked) where) => server.asked.indexWhere(where);

  /// A opens the Zone, warms up and logs set 1 (stored), then ticks set 2,
  /// whose save the server holds until [until] completes and then answers
  /// [outcome].
  Future<void> aWithSet2Held(
      WidgetTester t, Completer<void> until, Outcome outcome) async {
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    await warmUpIfAsked(t);
    await t.tap(logSetOf(0));
    await settle(t, 5);
    expect(logsOf(_set1.id), hasLength(1), reason: 'premise: set 1 is stored');
    server.script.add((
      where: (Asked a) =>
          a.table == 'workout_set_logs' &&
          a.method != 'GET' &&
          '${Uri.decodeQueryComponent(a.query)}${a.body}'.contains(_set2.id),
      outcome: outcome,
      until: until,
    ));
    await t.tap(logSetOf(1));
    await settle(t, 3);
  }

  Future<void> endWorkout(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.close).first);
    await settle(t, 5);
    expect(find.text('End Workout'), findsOneWidget,
        reason: 'premise: the End dialog is open');
    await t.tap(find.text('End Workout'));
    await settle(t, 5);
  }

  group('M23 A-08 · End waits for the set saves out before it abandons', () {
    testWidgets(
        'a held set save: no abandon until it answers, then the session is '
        'ended with the set stored', (t) async {
      final slow = Completer<void>();
      await aWithSet2Held(t, slow, Outcome.ok);
      await endWorkout(t);
      expect(abandons(), isEmpty,
          reason: 'THE defect: End abandoned the session while a set save '
              'was still out');

      slow.complete();
      await settle(t, 20);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true]);
      expect(abandons(), hasLength(1),
          reason: 'End goes on once the save has answered');
      final saveAt = firstAsked((a) =>
          a.table == 'workout_set_logs' &&
          a.method != 'GET' &&
          '${Uri.decodeQueryComponent(a.query)}${a.body}'.contains(_set2.id));
      final abandonAt = firstAsked(
          (a) => a.table == 'workout_sessions' && a.body.contains('abandoned'));
      expect(saveAt, lessThan(abandonAt));
      expect(find.text('home screen'), findsOneWidget,
          reason: 'the ended workout is left');
      await close(t);
    });

    testWidgets(
        'a held set save that fails: End still ends the workout once it has '
        'answered, and the failure is said', (t) async {
      final slow = Completer<void>();
      await aWithSet2Held(t, slow, Outcome.refused);
      await endWorkout(t);
      expect(abandons(), isEmpty,
          reason: 'THE defect: abandoned with the save still out');

      slow.complete();
      await settle(t, 20);
      expect(logsOf(_set2.id), isEmpty, reason: 'premise: the save failed');
      expect(abandons(), hasLength(1));
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'the failed save is said (M22 A-04), not swallowed');
      await close(t);
    });

    testWidgets(
        'a set save still out past the bound: nothing is abandoned, it is '
        'said, and End is offered again', (t) async {
      final slow = Completer<void>();
      await aWithSet2Held(t, slow, Outcome.ok);
      await endWorkout(t);
      await t.pump(const Duration(seconds: 21));
      await settle(t, 5);
      expect(abandons(), isEmpty,
          reason: 'not ended over a save that never answered');
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen._endWorkout.setSaves'));
      expect(find.textContaining("Couldn't end the workout"), findsOneWidget,
          reason: "End's existing failure message");
      expect(find.byType(ActiveWorkoutScreen), findsOneWidget,
          reason: 'left on the Zone to try again');

      slow.complete();
      await settle(t, 10);
      expect(abandons(), isEmpty,
          reason: 'the save answering later does not end it by itself');

      // Review W-3: offered again, and pressed again, it ends the workout.
      await t.pump(const Duration(seconds: 5)); // the toast goes
      await settle(t, 3);
      await endWorkout(t);
      await settle(t, 20);
      expect(abandons(), hasLength(1),
          reason: 'End pressed again, with nothing out, ends the workout');
      expect(find.text('home screen'), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'review W-1: Finish pressed while End waits wins, and End steps '
        'aside: no abandon, the session completed, filed once', (t) async {
      final slow = Completer<void>();
      await aWithSet2Held(t, slow, Outcome.ok);
      await endWorkout(t);
      expect(abandons(), isEmpty, reason: 'premise: End is waiting');
      expect(find.textContaining('Finish Early'), findsOneWidget,
          reason: 'premise: Finish is live while End waits');
      await t.tap(find.textContaining('Finish Early'));
      await settle(t, 3);

      slow.complete();
      await settle(t, 20);
      expect(abandons(), isEmpty,
          reason: 'THE defect (W-1): End abandoned the session Finish was '
              'completing');
      expect(server.sessions.map((s) => s['status']), ['completed']);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      expect(find.byType(WorkoutCompleteDialog), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'review W-2: End pressed again while it waits sends one abandon',
        (t) async {
      final slow = Completer<void>();
      await aWithSet2Held(t, slow, Outcome.ok);
      await endWorkout(t);
      expect(abandons(), isEmpty, reason: 'premise: End is waiting');
      await endWorkout(t);
      expect(abandons(), isEmpty, reason: 'premise: still waiting');

      slow.complete();
      await settle(t, 20);
      expect(abandons(), hasLength(1),
          reason: 'THE defect (W-2): each press sent its own abandon');
      expect(find.text('home screen'), findsOneWidget);
      await close(t);
    });

    testWidgets('control: nothing out, End abandons at once', (t) async {
      c.read(selectedWorkoutProvider.notifier).state = _workout;
      await mount(t);
      await warmUpIfAsked(t);
      await t.tap(logSetOf(0));
      await settle(t, 5);
      await endWorkout(t);
      expect(abandons(), hasLength(1));
      expect(find.text('home screen'), findsOneWidget);
      await close(t);
    });
  });
}
