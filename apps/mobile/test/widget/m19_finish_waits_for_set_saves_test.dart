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
import '../support/pump_until.dart';
import '../support/workout_members_server.dart';

// M19 · WK-FIN-1 (M18 review S11-6). Finish did not wait for set saves still
// in flight: the member ticked a set and pressed Finish while that set's save
// was out. Finish filed the workout (`workout_logs`), completed the session
// and drew the summary with the set counted — and when the save then failed,
// the summary and FIT-018's figures counted a set with no `workout_set_logs`
// row. Finish now waits for the set saves out when it is pressed; if one of
// them lets a ticked set go (its save failed, which is said), nothing is
// filed: the member can tick it again, or press Finish again without it.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer; `script` holds a set save until released).
//
// HOW TO SEE IT FAIL: restore
// lib/features/workout/presentation/active_workout_screen.dart from
// cplus-run/mission19/before_copies/wkfin1/.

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

  group('M19 WK-FIN-1 · Finish with a set save still out', () {
    testWidgets(
        'a save that then fails: nothing is filed, the set is offered '
        'again, and a second Finish files what was stored', (t) async {
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      holdSet2(slow, Outcome.refused);
      await t.tap(logSetOf(1));
      await settle(t, 3);
      expect(doneInMemory(_set2.id), true, reason: 'premise: ticked');
      expect(find.textContaining('Finish Early (2/$_totalSets sets)'),
          findsOneWidget,
          reason: 'premise: counted while its save is out');

      await t.tap(finish());
      await settle(t, 5);
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: "THE defect: Finish filed the workout before the set's "
              'save had answered');
      expect(dialogShown(), isFalse,
          reason: 'THE defect: the summary was drawn with the set counted');

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id), isEmpty, reason: 'premise: the save failed');
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'the member is told');
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: 'a workout is not filed with a ticked set that was not '
              'stored');
      expect(dialogShown(), isFalse);
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'the set is offered again');
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget);

      // Pressed again (nothing out now): filed once, with what was stored.
      await t.pump(const Duration(seconds: 5)); // the failure toast goes
      await settle(t, 3);
      await t.tap(finish());
      await settle(t, 10);
      expect(dialogShown(), isTrue, reason: 'a second Finish finishes');
      expect(setsInSummary(t), 1);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      await close(t);
    });

    testWidgets('a save that then succeeds: Finish waits, then files the set',
        (t) async {
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      holdSet2(slow, Outcome.ok);
      await t.tap(logSetOf(1));
      await settle(t, 3);

      await t.tap(finish());
      await settle(t, 5);
      expect(server.writes(to: 'workout_logs'), isEmpty,
          reason: "THE defect: filed before the set's save had answered");

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true]);
      expect(dialogShown(), isTrue);
      expect(setsInSummary(t), 2);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      expect(failures, isEmpty);
      await close(t);
    });

    testWidgets('Finish pressed again while it waits files once', (t) async {
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      holdSet2(slow, Outcome.ok);
      await t.tap(logSetOf(1));
      await settle(t, 3);
      final button = find
          .ancestor(of: finish(), matching: find.byType(ElevatedButton))
          .evaluate()
          .single;
      final at = t.getCenter(finish());
      await t.tap(finish());
      await t.pump();
      expect((button.widget as ElevatedButton).onPressed, isNull,
          reason: 'Finish is not offered again while it waits');
      await t.tapAt(at);
      await settle(t, 3);
      slow.complete();
      await settle(t, 10);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      expect(setsInSummary(t), 2);
      await close(t);
    });

    testWidgets(
        'the member leaves while Finish waits: nothing is filed as '
        'the next one', (t) async {
      await aBoundWithSet1(t);
      final slow = Completer<void>();
      holdSet2(slow, Outcome.ok);
      await t.tap(logSetOf(1));
      await settle(t, 3);
      await t.tap(finish());
      await settle(t, 3);
      await t.runAsync(() async {
        await signInAs(memberB);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      });
      await pumpUntil(t, () => c.read(restoringUserIdProvider) == memberB,
          what: 'the switch');
      slow.complete();
      await settle(t, 10);
      expect(server.writes(to: 'workout_logs', by: memberB), isEmpty,
          reason: "A's workout filed as B");
      expect(server.writes(to: 'workout_logs'), isEmpty);
      expect(server.writes(by: memberB), isEmpty);
      await close(t);
    });

    testWidgets('control: with no save out, Finish files at once', (t) async {
      await aBoundWithSet1(t);
      await t.tap(finish());
      await settle(t, 10);
      expect(dialogShown(), isTrue);
      expect(setsInSummary(t), 1);
      expect(server.writes(to: 'workout_logs'), hasLength(1));
      expect(failures, isEmpty);
      await close(t);
    });
  });
}
