// Mission 24 · M23-NF-06 (M23 review W round 2, interleaving 1) · Finish
// pressed while End's abandon is already in flight.
//
// End (`_endWorkout`) passes its own guard (`_closed || _saving`, M23 W-1),
// then sends `abandonSession` and waits for it. It does not set `_saving`, so
// Finish stays live for that round trip, and Finish did not ask whether End
// was under way: it filed the workout log and sent `completeSession` for the
// very session End was abandoning, raced the abandon, and raised the
// celebration over a screen End was leaving. (Pre-existing; one round trip.)
//
// Finish now does nothing while End's abandon is out. Only then: a Finish
// pressed while End still WAITS for the set saves keeps winning, and End steps
// aside (M23 W-1, m23_p3_a08_end_waits_for_set_saves_test.dart). If the
// abandon fails, End says so (existing) and Finish works as before.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer; `script` holds the abandon until a Completer is
// completed). The A-08 test's harness, copied. MOCKED.
// HOW TO SEE IT FAIL: active_workout_screen.dart before M24 W
// (cplus-run/mission24/impl/W/before/, logs/NF-06_before.log).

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

final _workout = WorkoutService().getSampleWorkouts().first;
final _set1 = _workout.exercises.first.sets[0];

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

  List<Asked> abandons() => [
        for (final w in server.writes(to: 'workout_sessions'))
          if (w.body.contains('abandoned')) w
      ];

  List<Asked> completions() => [
        for (final w in server.writes(to: 'workout_sessions'))
          if (w.body.contains('"status":"completed"')) w
      ];

  List<Asked> logs() => server.writes(to: 'workout_logs');

  /// A opens the Zone, warms up and logs set 1 (stored): nothing is out.
  Future<void> aWithSet1(WidgetTester t) async {
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    await warmUpIfAsked(t);
    await t.tap(logSetOf(0));
    await settle(t, 5);
    expect([
      for (final r in server.setLogs)
        if (r['set_id'] == _set1.id) r
    ], hasLength(1), reason: 'premise: set 1 is stored');
  }

  /// The next abandon is answered [outcome], once [until] completes.
  void holdAbandon(Completer<void> until, Outcome outcome) =>
      server.script.add((
        where: (Asked a) =>
            a.table == 'workout_sessions' &&
            a.method == 'PATCH' &&
            a.body.contains('abandoned'),
        outcome: outcome,
        until: until,
      ));

  Future<void> endWorkout(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.close).first);
    await settle(t, 5);
    expect(find.text('End Workout'), findsOneWidget,
        reason: 'premise: the End dialog is open');
    await t.tap(find.text('End Workout'));
    await settle(t, 5);
  }

  Future<void> finish(WidgetTester t) async {
    await t.tap(find.textContaining('Finish Early'));
    await settle(t, 5);
  }

  group('M23-NF-06 · Finish pressed while End\'s abandon is in flight', () {
    testWidgets(
        'End\'s abandon out, then Finish: nothing filed, nothing completed, '
        'no celebration', (t) async {
      final slow = Completer<void>();
      await aWithSet1(t);
      holdAbandon(slow, Outcome.ok);
      await endWorkout(t);
      expect(abandons(), hasLength(1), reason: 'premise: the abandon is out');
      expect(find.textContaining('Finish Early'), findsOneWidget,
          reason: 'premise: Finish is live while the abandon is out');

      await finish(t);
      expect(logs(), isEmpty,
          reason: 'THE defect: Finish filed the workout End was ending');
      expect(completions(), isEmpty,
          reason: 'THE defect: a completion raced the abandon');

      slow.complete();
      await settle(t, 20);
      expect(logs(), isEmpty);
      expect(completions(), isEmpty);
      expect(abandons(), hasLength(1));
      expect(server.sessions.map((s) => s['status']), ['abandoned']);
      expect(find.byType(WorkoutCompleteDialog), findsNothing,
          reason: 'no celebration over a workout End ended');
      expect(find.text('home screen'), findsOneWidget,
          reason: 'End left the Zone; Finish raised nothing over it');
      await close(t);
    });

    testWidgets(
        'End\'s abandon out and refused, Finish pressed meanwhile: nothing '
        'filed while it is out; End\'s failure is said; Finish then works',
        (t) async {
      final slow = Completer<void>();
      await aWithSet1(t);
      holdAbandon(slow, Outcome.refused);
      await endWorkout(t);
      expect(abandons(), hasLength(1), reason: 'premise: the abandon is out');

      await finish(t);
      expect(logs(), isEmpty,
          reason: 'THE defect: Finish filed while End\'s abandon was out');
      expect(completions(), isEmpty,
          reason: 'THE defect: a completion raced the abandon');

      slow.complete();
      await settle(t, 10);
      expect(find.textContaining("Couldn't end the workout"), findsOneWidget,
          reason: "End's existing failure message");
      expect(find.byType(ActiveWorkoutScreen), findsOneWidget,
          reason: 'left on the Zone');
      await t.pump(const Duration(seconds: 5)); // the toast goes
      await settle(t, 3);

      await finish(t);
      await settle(t, 20);
      expect(logs(), hasLength(1));
      expect(completions(), hasLength(1));
      expect(server.sessions.map((s) => s['status']), ['completed']);
      expect(find.byType(WorkoutCompleteDialog), findsOneWidget);
      await close(t);
    });
  });

  group('controls (as before M24)', () {
    testWidgets('End fails, then Finish: the workout is completed', (t) async {
      final slow = Completer<void>();
      await aWithSet1(t);
      holdAbandon(slow, Outcome.refused);
      await endWorkout(t);
      slow.complete();
      await settle(t, 10);
      expect(find.textContaining("Couldn't end the workout"), findsOneWidget);
      await t.pump(const Duration(seconds: 5));
      await settle(t, 3);

      await finish(t);
      await settle(t, 20);
      expect(logs(), hasLength(1));
      expect(completions(), hasLength(1));
      expect(server.sessions.map((s) => s['status']), ['completed']);
      expect(find.byType(WorkoutCompleteDialog), findsOneWidget);
      await close(t);
    });

    testWidgets('plain Finish: filed once, completed, celebrated', (t) async {
      await aWithSet1(t);
      await finish(t);
      await settle(t, 20);
      expect(abandons(), isEmpty);
      expect(logs(), hasLength(1));
      expect(completions(), hasLength(1));
      expect(server.sessions.map((s) => s['status']), ['completed']);
      expect(find.byType(WorkoutCompleteDialog), findsOneWidget);
      await close(t);
    });

    testWidgets('plain End: abandoned, home once', (t) async {
      await aWithSet1(t);
      await endWorkout(t);
      await settle(t, 10);
      expect(abandons(), hasLength(1));
      expect(logs(), isEmpty);
      expect(server.sessions.map((s) => s['status']), ['abandoned']);
      expect(find.text('home screen'), findsOneWidget);
      await close(t);
    });
  });
}
