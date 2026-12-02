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

// R-RM3-03 · a resumed workout's logged sets are read back from the server
// (`_restoreLoggedSets`). That read had no `_closed` guard: when the member
// finished (or ended) the workout before the read answered, the late answer
// wrote the FILED session's sets back into the in-memory workout under the
// finish dialog — the finish had just cleared them — so a "Done" Zone held a
// finished workout's sets again. A restore answering after the workout closed
// now changes nothing (and says nothing: there is no workout to restore into).
//
// The real screen and services; only the network is faked.
//
// HOW TO SEE IT FAIL: remove `!_closed &&` from the restore condition in
// active_workout_screen.dart `_restoreLoggedSets`.

final _workout = WorkoutService().getSampleWorkouts().first;
final _ex = _workout.exercises.first;
final _set1 = _ex.sets.first;

void main() {
  late WorkoutMembersServer server;
  late ProviderContainer c;
  late List<AppFailure> failures;
  Completer<void>? restoreHold;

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
    // A's open session for this workout, with set 1 already logged.
    final session = server.seedSession(memberA,
        workoutId: _workout.id, title: _workout.title);
    server.setLogs.add({
      'id': 'log-1',
      'session_id': session['id'],
      'user_id': memberA,
      'exercise_name': _ex.exercise.name,
      'exercise_id': _ex.exercise.id,
      'exercise_instance_id': _ex.instanceId,
      'set_id': _set1.id,
      'set_number': 1,
      'reps': 8,
      'weight_kg': 50,
      'completed': true,
    });
    // Hold only the FIRST set-log read (the resume's restore).
    restoreHold = Completer<void>();
    var first = true;
    server.heldByWhere = restoreHold;
    server.holdWhere = (a) {
      if (a.method == 'GET' && a.table == 'workout_set_logs' && first) {
        first = false;
        return true;
      }
      return false;
    };
  });

  tearDown(() {
    if (!(restoreHold?.isCompleted ?? true)) restoreHold!.complete();
    resetFailureSink();
    c.dispose();
  });

  Future<void> settle(WidgetTester t, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      // Real time too: the client decodes answers off the fake clock.
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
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
        GoRoute(path: '/active-workout', builder: (_, __) => const ActiveWorkoutScreen()),
      ]),
    ]);
    addTearDown(router.dispose);
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  bool restoreAsked() => server.asked
      .any((a) => a.method == 'GET' && a.table == 'workout_set_logs');

  bool? set1Done() => c.read(activeWorkoutProvider)[_set1.id]?['completed'] as bool?;

  testWidgets('control: the late restore of an OPEN resumed workout seats the '
      'logged set', (t) async {
    await mount(t);
    expect(restoreAsked(), isTrue, reason: 'premise: the resume reads its sets');
    expect(set1Done(), isNot(true), reason: 'premise: held, not yet restored');
    restoreHold!.complete();
    await settle(t);
    expect(set1Done(), isTrue, reason: 'the logged set is restored');
    await close(t);
  });

  testWidgets('a restore answering after Finish changes nothing', (t) async {
    await mount(t);
    expect(restoreAsked(), isTrue, reason: 'premise: the resume reads its sets');
    await t.tap(find.textContaining('Finish Early'));
    await settle(t, 10);
    // Finish files and clears the in-memory workout; the dialog is up.
    expect(c.read(activeWorkoutProvider), isEmpty,
        reason: 'premise: the finish cleared the workout');
    restoreHold!.complete();
    await settle(t);
    expect(c.read(activeWorkoutProvider), isEmpty,
        reason: "THE defect: the filed session's sets were restored under the "
            'finish dialog');
    expect(failures.where((f) => f.origin.contains('_restoreLoggedSets')), isEmpty);
    await close(t);
  });
}
