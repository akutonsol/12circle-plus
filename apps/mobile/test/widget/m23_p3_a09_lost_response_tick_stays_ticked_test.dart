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

// M23 · P3 · A-09 (M21 area A, UNCONFIRMED end to end: the premise is a
// network condition). A tick whose save reached the table but whose answer
// was lost (the connection dropped after the write) was un-ticked on the
// client as if nothing had been stored (M18 A1 / S12-1 let a failed
// completing save's completion go). The row was stored `completed = true`,
// so every later save of the set — a note, say — went out with
// `completed: false`, which migration 120's
// `workout_set_logs_protect_history` trigger refuses ("a completed set cannot
// be un-completed"): each such edit then failed too.
//
// Before a failed completing save lets the completion go, the set's stored
// row is now read back: stored as done, the set stays done.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer: `Outcome.lost` makes the write, then drops the
// connection). The fake has no trigger 120, so the test asserts what the
// client SENDS for the set afterwards.
//
// HOW TO SEE IT FAIL: remove the stored-row read in `_persistSet`'s `catch`
// (lib/features/workout/presentation/active_workout_screen.dart).

final _workout = WorkoutService().getSampleWorkouts().first;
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

  List<Asked> setWritesFor(String setId) => [
        for (final w in server.writes(to: 'workout_set_logs'))
          if ('${Uri.decodeQueryComponent(w.query)}${w.body}'.contains(setId)) w
      ];

  bool? doneInMemory(String setId) =>
      c.read(activeWorkoutProvider)[setId]?['completed'] as bool?;

  bool isSet2Write(Asked a) =>
      a.table == 'workout_set_logs' &&
      a.method != 'GET' &&
      '${Uri.decodeQueryComponent(a.query)}${a.body}'.contains(_set2.id);

  /// A opens the Zone, warms up and logs set 1 (stored). Set 2's first write
  /// is answered [outcome]; then set 2 is ticked. [readBackFails]: from
  /// then on, every read of `workout_set_logs` answers 500.
  Future<void> tickSet2(WidgetTester t, Outcome outcome,
      {bool readBackFails = false}) async {
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    await warmUpIfAsked(t);
    await t.tap(logSetOf(0));
    await settle(t, 5);
    expect(logsOf(_set1.id), hasLength(1), reason: 'premise: set 1 is stored');
    expect(c.read(activeWorkoutProvider.notifier).sessionId, isNotNull,
        reason: 'premise: the session is bound');
    // Set 2 has no row yet: its save's update matches nothing and it is
    // inserted. The insert is the write scripted here.
    server.script.add((
      where: (Asked a) => isSet2Write(a) && a.method == 'POST',
      outcome: outcome,
      until: null,
    ));
    if (readBackFails) server.fails.add('GET workout_set_logs:$memberA');
    await t.tap(logSetOf(1));
    await settle(t, 10);
    expect(failures.map((f) => f.origin),
        contains('ActiveWorkoutScreen._persistSet'),
        reason: 'premise: the completing save of set 2 failed on the client');
  }

  /// Types a note into set 2's row; the row saves it after its debounce.
  Future<void> noteOnSet2(WidgetTester t) async {
    final row2 = find.byType(SetTrackerRow).at(1);
    await t.tap(
        find.descendant(of: row2, matching: find.byIcon(Icons.notes_outlined)));
    await settle(t, 5);
    final note = find.descendant(
        of: row2, matching: find.widgetWithText(TextField, 'Add set note...'));
    expect(note, findsOneWidget, reason: 'premise: the note field is open');
    await t.enterText(note, 'felt easy');
    await t.pump(const Duration(milliseconds: 700)); // the row's debounce
    await settle(t, 5);
  }

  group('M23 A-09 · a tick whose answer was lost', () {
    testWidgets(
        'stored as done, the set stays done, and its next save says done',
        (t) async {
      await tickSet2(t, Outcome.lost);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true],
          reason: 'premise: the write reached the table before the '
              'connection dropped');
      expect(doneInMemory(_set2.id), isTrue,
          reason: 'THE defect: a set stored as done was un-ticked on the '
              'client because the answer to its save was lost');
      // Review W-7: the read-back is of THIS session, after the lost insert.
      final sid = c.read(activeWorkoutProvider.notifier).sessionId;
      final insertAt =
          server.asked.indexWhere((a) => isSet2Write(a) && a.method == 'POST');
      final readAt = server.asked.indexWhere((a) =>
          a.table == 'workout_set_logs' &&
          a.method == 'GET' &&
          Uri.decodeQueryComponent(a.query).contains('session_id=eq.$sid'));
      expect(insertAt, isNonNegative, reason: 'premise: set 2 was inserted');
      expect(readAt, greaterThan(insertAt),
          reason: 'the stored rows of this session are read back after the '
              'failed save, before the completion is let go');
      expect(find.textContaining('Finish Early (2/$_totalSets sets)'),
          findsOneWidget);
      expect(find.textContaining("Couldn't save that set"), findsOneWidget,
          reason: 'the failed answer is still said, as before');

      final before = setWritesFor(_set2.id).length;
      await noteOnSet2(t);
      final after = setWritesFor(_set2.id).skip(before).toList();
      expect(after, isNotEmpty, reason: 'premise: the note was saved');
      for (final w in after) {
        expect(w.body, isNot(contains('"completed":false')),
            reason: 'THE defect: the next save un-completed a stored done '
                'set, which trigger 120 refuses on every edit');
        expect(w.body, contains('"completed":true'));
      }
      expect(logsOf(_set2.id).map((r) => r['completed']), [true]);
      expect(logsOf(_set2.id).single['notes'], 'felt easy');
      await close(t);
    });

    testWidgets(
        'review W-7: the member changed while the save was out: nothing is '
        'read back for the next member', (t) async {
      c.read(selectedWorkoutProvider.notifier).state = _workout;
      await mount(t);
      await warmUpIfAsked(t);
      await t.tap(logSetOf(0));
      await settle(t, 5);
      expect(logsOf(_set1.id), hasLength(1), reason: 'premise: set 1 stored');
      final slow = Completer<void>();
      server.script.add((
        where: (Asked a) => isSet2Write(a) && a.method == 'POST',
        outcome: Outcome.lost,
        until: slow,
      ));
      await t.tap(logSetOf(1));
      await settle(t, 3);
      expect(doneInMemory(_set2.id), isTrue, reason: 'premise: ticked');

      await t.runAsync(() async {
        await signInAs(memberB);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      });
      await settle(t, 5);
      expect(c.read(restoringUserIdProvider), memberB,
          reason: 'premise: B is signed in');
      final from = server.asked.length;

      slow.complete();
      await settle(t, 10);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true],
          reason: "premise: A's insert landed before the connection dropped");
      expect(
          server.asked.skip(from).where((a) =>
              a.table == 'workout_set_logs' &&
              a.method == 'GET' &&
              a.who == memberB),
          isEmpty,
          reason: "A's read-back was sent as B");
      await close(t);
    });

    testWidgets(
        'control: a completing save that stored nothing still lets the set go',
        (t) async {
      await tickSet2(t, Outcome.refused);
      expect(logsOf(_set2.id), isEmpty, reason: 'premise: nothing stored');
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'M18 A1: never shown as done with no stored row');
      expect(find.textContaining('Finish Early (1/$_totalSets sets)'),
          findsOneWidget);
      await close(t);
    });

    testWidgets(
        'control: when the read-back fails too, the set is let go as before',
        (t) async {
      await tickSet2(t, Outcome.lost, readBackFails: true);
      expect(logsOf(_set2.id).map((r) => r['completed']), [true],
          reason: 'premise: stored, but the app cannot find out');
      expect(doneInMemory(_set2.id), isNot(true),
          reason: 'unconfirmed: the existing rule (offered again) stands');
      await close(t);
    });
  });
}
