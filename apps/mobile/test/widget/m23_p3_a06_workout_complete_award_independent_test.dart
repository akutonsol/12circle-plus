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

// M23 · P3 · A-06 (M21 area A). Finish awards two things for a filed
// workout: the daily score's workout points (`daily_scores`, read then
// upserted) and the +25 `workout_complete` score event (`award_points`).
// They shared one `try`, so a failed `daily_scores` read or upsert skipped
// the `workout_complete` award, and nothing ever retried it: the +25 was
// lost for good. Each award now stands on its own.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer, as the M22 A-04 tests use it).
//
// HOW TO SEE IT FAIL: put both awards back in one `try` in
// `_completeWorkout` (lib/features/workout/presentation/
// active_workout_screen.dart).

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

  Future<void> warmUpIfAsked(WidgetTester t) async {
    if (find.textContaining('Warmed Up').evaluate().isNotEmpty) {
      await t.tap(find.textContaining('Warmed Up'));
      await settle(t);
    }
  }

  Finder logSetOf(int i) => find.descendant(
      of: find.byType(SetTrackerRow).at(i),
      matching: find.bySemanticsLabel('Log set'));

  Finder finish() => find.textContaining('Finish Early');

  bool dialogShown() =>
      find.byType(WorkoutCompleteDialog).evaluate().isNotEmpty;

  List<Asked> completeAwards() => [
        for (final w in server.writes(to: 'award_points'))
          if (w.body.contains('workout_complete')) w
      ];

  /// A opens the Zone, warms up, logs set 1 (stored) and presses Finish.
  Future<void> logOneAndFinish(WidgetTester t) async {
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    await warmUpIfAsked(t);
    await t.tap(logSetOf(0));
    await settle(t, 5);
    expect(server.setLogs, hasLength(1), reason: 'premise: set 1 is stored');
    await t.tap(finish());
    await settle(t, 20);
  }

  group('M23 A-06 · the two Finish awards stand on their own', () {
    testWidgets(
        'a failed daily_scores upsert still sends the workout_complete award',
        (t) async {
      server.fails.add('POST daily_scores:$memberA');
      await logOneAndFinish(t);

      expect(server.writes(to: 'workout_logs'), hasLength(1),
          reason: 'premise: the workout was filed');
      expect(server.writes(to: 'daily_scores'), hasLength(1),
          reason: 'premise: the daily score upsert was sent (and refused)');
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen.workoutPoints'),
          reason: 'premise: the refused upsert is recorded');
      expect(completeAwards(), hasLength(1),
          reason: 'THE defect: one try wrapped both awards, so a failed '
              'daily_scores upsert skipped the +25 workout_complete award for '
              'good');
      expect(completeAwards().single.body, contains(_workout.id));
      expect(dialogShown(), isTrue,
          reason: 'a failed award does not stop the filed workout finishing');
      await close(t);
    });

    testWidgets(
        'a failed daily_scores read still sends the workout_complete award',
        (t) async {
      server.fails.add('GET daily_scores:$memberA');
      await logOneAndFinish(t);

      expect(server.writes(to: 'workout_logs'), hasLength(1),
          reason: 'premise: the workout was filed');
      expect(server.writes(to: 'daily_scores'), isEmpty,
          reason: 'premise: the read failed, so nothing was upserted');
      expect(completeAwards(), hasLength(1),
          reason: 'THE defect: the failed read skipped the award');
      expect(dialogShown(), isTrue);
      await close(t);
    });

    testWidgets('control: both awards succeed, each is sent once', (t) async {
      await logOneAndFinish(t);
      expect(server.writes(to: 'daily_scores'), hasLength(1));
      expect(completeAwards(), hasLength(1));
      expect(failures.where((f) => f.origin.startsWith('ActiveWorkoutScreen')),
          isEmpty);
      expect(dialogShown(), isTrue);
      await close(t);
    });
  });
}
