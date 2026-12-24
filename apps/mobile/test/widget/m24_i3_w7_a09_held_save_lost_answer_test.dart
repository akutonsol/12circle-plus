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

// Mission 24 · Item 3 · batch JR · M23-W-7 (FIX_REVIEW_P3_W, W-7): the A-09
// read-back on the HELD path, which had no test.
//
// M23 · A-09: a ticked set whose save reached the table but whose answer was
// lost is read back before its completion is let go; stored as done, it
// stays done. The A-09 tests tick set 2 with the session already bound. Here
// set 1 is ticked while the session is still being opened, so its save is
// HELD for the bind (`holdForBind`, C14-62d-02): a held save that fails lets
// its set go at once (`notSaved` → `releaseUnsaved`), so the read-back is the
// only thing that keeps a stored tick on this path.
//
// Test only: the behaviour exists (A-09). It cannot fail first on the
// current code; the mutants in impl/I3_JR/notes.md are the evidence.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer: `holds` keeps the session insert waiting,
// `Outcome.lost` makes the write and then drops the connection). MOCKED.

final _workout = WorkoutService().getSampleWorkouts().first;
final _set1 = _workout.exercises.first.sets[0];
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

  bool isSet1Write(Asked a) =>
      a.table == 'workout_set_logs' &&
      a.method != 'GET' &&
      '${Uri.decodeQueryComponent(a.query)}${a.body}'.contains(_set1.id);

  /// A opens the Zone with the session insert held, and ticks set 1: its
  /// save waits on the bind. Set 1's insert is answered [outcome]; then the
  /// start is let through.
  Future<void> tickSet1WhileStartHeld(WidgetTester t, Outcome outcome) async {
    final start =
        server.holds['POST workout_sessions:$memberA'] = Completer<void>();
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    expect(c.read(activeWorkoutProvider.notifier).sessionId, isNull,
        reason: 'premise: no session is bound yet');
    server.script.add((
      where: (Asked a) => isSet1Write(a) && a.method == 'POST',
      outcome: outcome,
      until: null,
    ));
    await t.tap(logSetOf(0));
    await settle(t, 3);
    expect(doneInMemory(_set1.id), isTrue, reason: 'premise: ticked');
    expect(server.setLogs, isEmpty,
        reason: 'premise: its save is held for the bind');

    start.complete();
    await settle(t);
    expect(c.read(activeWorkoutProvider.notifier).sessionId,
        server.sessions.single['id'],
        reason: 'premise: the session bound late');
    expect(failures.map((f) => f.origin),
        contains('ActiveWorkoutScreen._persistSet'),
        reason: 'premise: the held save of set 1 failed on the client');
  }

  group('M23 A-09 · the held path (review W-7)', () {
    testWidgets(
        'a held save whose answer was lost: stored as done, set 1 stays done, '
        'and its next save says done', (t) async {
      await tickSet1WhileStartHeld(t, Outcome.lost);
      final sid = c.read(activeWorkoutProvider.notifier).sessionId;
      expect(logsOf(_set1.id).map((r) => (r['session_id'], r['completed'])),
          [(sid, true)],
          reason: 'premise: the write reached the table before the '
              'connection dropped');
      expect(doneInMemory(_set1.id), isTrue,
          reason: 'a held save that failed let its set go at once; stored as '
              'done, it must stay done');
      final insertAt =
          server.asked.indexWhere((a) => isSet1Write(a) && a.method == 'POST');
      final readAt = server.asked.indexWhere((a) =>
          a.table == 'workout_set_logs' &&
          a.method == 'GET' &&
          Uri.decodeQueryComponent(a.query).contains('session_id=eq.$sid'));
      expect(insertAt, isNonNegative, reason: 'premise: set 1 was inserted');
      expect(readAt, greaterThan(insertAt),
          reason: 'the bound session is read back after the lost insert');
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget);
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'the failed answer is still said, as on the bound path');

      // Its next save (a note) must not un-complete the stored done row.
      await warmUpIfAsked(t);
      final before = server.asked.length;
      final row1 = find.byType(SetTrackerRow).at(0);
      await t.tap(find.descendant(
          of: row1, matching: find.byIcon(Icons.notes_outlined)));
      await settle(t, 5);
      await t.enterText(
          find.descendant(
              of: row1,
              matching: find.widgetWithText(TextField, 'Add set note...')),
          'felt easy');
      await t.pump(const Duration(milliseconds: 700)); // the row's debounce
      await settle(t, 5);
      final after = [
        for (final a in server.asked.skip(before))
          if (isSet1Write(a)) a
      ];
      expect(after, isNotEmpty, reason: 'premise: the note was saved');
      for (final w in after) {
        expect(w.body, isNot(contains('"completed":false')),
            reason: 'the next save would un-complete a stored done set, which '
                'trigger 120 refuses on every edit');
        expect(w.body, contains('"completed":true'));
      }
      expect(logsOf(_set1.id).single['notes'], 'felt easy');
      await close(t);
    });

    testWidgets(
        'control: a held save that stored nothing still lets set 1 go '
        '(RM-3 F1)', (t) async {
      await tickSet1WhileStartHeld(t, Outcome.refused);
      expect(logsOf(_set1.id), isEmpty, reason: 'premise: nothing stored');
      expect(doneInMemory(_set1.id), isNot(true),
          reason: 'never shown as done with no stored row');
      expect(find.textContaining('Finish Early (0/$_totalSets sets)'),
          findsOneWidget);
      await close(t);
    });
  });
}
