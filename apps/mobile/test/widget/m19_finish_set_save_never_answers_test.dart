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

// Mission 19 · review finding R-1 · Finish could wait for ever on a set save
// that never answers.
//
// WK-FIN-1 made Finish wait for the set saves still out before filing. The
// wait had no bound: a save on a half-open socket (Wi-Fi to LTE) may not
// answer for minutes, and meanwhile Finish spun and End session was
// disabled — the member could neither finish nor end. The wait is now
// bounded (20 s); past it, nothing is filed, the failure is recorded and
// said with the house helper, and Finish is offered again.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer; `script` holds a set save until released) — the
// harness of m19_finish_waits_for_set_saves_test.
//
// HOW TO SEE IT FAIL: restore
// lib/features/workout/presentation/active_workout_screen.dart from
// cplus-run/mission19/before_copies/r1/.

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

  Finder finish() => find.textContaining('Finish Early');

  bool dialogShown() =>
      find.byType(WorkoutCompleteDialog).evaluate().isNotEmpty;

  int setsInSummary(WidgetTester t) => t
      .widget<WorkoutCompleteDialog>(find.byType(WorkoutCompleteDialog))
      .setsLogged;

  /// Set 2's save is held until [until] completes, then answered [outcome].
  void holdSet2(Completer<void> until, Outcome outcome) => server.script.add((
        where: (Asked a) =>
            a.table == 'workout_set_logs' &&
            a.method != 'GET' &&
            '${a.query}${a.body}'.contains(_set2.id),
        outcome: outcome,
        until: until,
      ));

  group('M19 R-1 · a set save that never answers', () {
    testWidgets(
        'Finish stops waiting, files nothing, says so, and is offered '
        'again; once the save lands, Finish files it', (t) async {
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      holdSet2(slow, Outcome.ok);
      await t.tap(logSetOf(1));
      await settle(t, 3);
      await t.tap(finish());
      await settle(t, 5);
      expect(server.writes(to: 'workout_logs'), isEmpty, reason: 'premise');

      await t.pump(const Duration(seconds: 21));
      await settle(t, 3);
      expect(
          find.textContaining("Couldn't finish this workout"), findsOneWidget,
          reason: 'THE defect: Finish spun for ever, saying nothing');
      final button =
          find.ancestor(of: finish(), matching: find.byType(ElevatedButton));
      expect(t.widget<ElevatedButton>(button).onPressed, isNotNull,
          reason: 'THE defect: Finish was never offered again');
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: 'nothing is filed while a ticked set is unsaved');
      expect(dialogShown(), isFalse);
      expect(failures.map((f) => f.origin),
          contains('ActiveWorkoutScreen.finish.setSaves'));

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id), hasLength(1), reason: 'the save landed');
      await t.pump(const Duration(seconds: 5)); // the toast goes
      await settle(t, 3);
      await t.tap(finish());
      await settle(t, 10);
      expect(dialogShown(), isTrue);
      expect(setsInSummary(t), 2);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      await close(t);
    });

    testWidgets('control: a save that answers within the bound is waited for',
        (t) async {
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      holdSet2(slow, Outcome.ok);
      await t.tap(logSetOf(1));
      await settle(t, 3);
      await t.tap(finish());
      await settle(t, 5);
      await t.pump(const Duration(seconds: 15));
      expect(find.textContaining("Couldn't finish this workout"), findsNothing);
      slow.complete();
      await settle(t, 10);
      expect(dialogShown(), isTrue);
      expect(setsInSummary(t), 2);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      await close(t);
    });
  });
}
