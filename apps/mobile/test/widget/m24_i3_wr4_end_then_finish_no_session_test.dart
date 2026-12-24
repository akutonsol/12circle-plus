import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, signInAs;
import '../support/workout_members_server.dart';

// Mission 24 · Item 3 · batch JR · REVIEW_W W-R4 (M23 FIX_REVIEW_P3_W F-4).
//
// End pressed while the session is still being opened, then Finish pressed
// while End waits, and the opening fails: there is no session. End checks
// `_saving` (Finish's "I was pressed") only when there IS a session (M23
// W-1: then Finish wins and End steps aside). With no session, End goes on:
// it closes the workout (nothing to abandon), clears the selection and goes
// Home, and Finish, resuming after it, finds no workout and files nothing.
// That held only because End's continuation ran first: both wait on the
// same opening, and End was waiting first. Run the other way round, Finish
// filed a `workout_logs` row for the workout End was ending.
//
// `_completeWorkout` now says so: End under way with no session ⇒ Finish
// steps aside, whichever continuation runs first. Under today's order the
// outcome is the same as before (this test passes on the code before the
// guard); the order-flip mutant in impl/I3_JR/notes.md is what shows the
// guard is load-bearing.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer: the session insert is held, then refused). MOCKED.

final _workout = WorkoutService().getSampleWorkouts().first;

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

  Future<void> endWorkout(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.close).first);
    await settle(t, 5);
    expect(find.text('End Workout'), findsOneWidget,
        reason: 'premise: the End dialog is open');
    await t.tap(find.text('End Workout'));
    await t.pump();
  }

  testWidgets(
      'End, then Finish, while the session is opening, and it fails: End '
      'closes the workout, and Finish files nothing', (t) async {
    final start =
        server.holds['POST workout_sessions:$memberA'] = Completer<void>();
    server.fails.add('POST workout_sessions:$memberA');
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    expect(c.read(activeWorkoutProvider.notifier).sessionId, isNull,
        reason: 'premise: the session is still being opened');

    await endWorkout(t);
    expect(find.textContaining('Finish Early'), findsOneWidget,
        reason: 'premise: Finish is live while End waits');
    await t.tap(find.textContaining('Finish Early'));
    await t.pump();

    start.complete();
    await settle(t, 30);

    expect(server.sessions.where((s) => s['status'] == 'in_progress'), isEmpty,
        reason: 'premise: no session was opened');
    expect(server.writes(to: 'workout_logs'), isEmpty,
        reason: 'Finish filed the workout End was ending');
    expect(find.byType(WorkoutCompleteDialog), findsNothing,
        reason: 'nothing is celebrated');
    expect(c.read(selectedWorkoutProvider), isNull,
        reason: 'End cleared the ended workout');
    expect(find.text('home screen'), findsOneWidget, reason: 'End went Home');
    await close(t);
  });
}
