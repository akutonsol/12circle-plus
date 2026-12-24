import 'dart:async';
import 'dart:io';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/train_hub_screen.dart';
import 'package:circle_fitness/features/workout/presentation/workout_detail_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/week_row_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, signInAs;
import '../support/workout_members_server.dart';

// M15 · the Train hub's and the workout review's "Begin session" skipped the
// session binding that every other Zone entry point goes through
// (`selectWorkoutForZone`, zone_entry.dart).
//
// Both selected the PROGRAM's workout and went to the Zone. With a session
// already open for that day — one in which the client swapped Barbell Squat for
// Goblet Squat (new `swap-…` ids, kept in the session's snapshot) and logged
// sets against it — the Zone resumed the session with the program's workout,
// so the swap and its logged sets had nowhere to go.
//
// Each tap is the real hub and the real review screen over the real services;
// only the network is faked. The Zone itself is a placeholder: what is pinned
// here is the workout the entry point hands it.

const _program = 'Leg Day of A';
const _snapshot = 'Leg Day of A · as the session holds it, with the swap';
const _days = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday',
];

void main() {
  late WorkoutMembersServer server;
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // The hub's exercise pictures go through a disk cache: it never answers.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) => Completer<Object?>().future);
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> day(String title, String exercise, String instanceId) => {
        'id': 'pw-$memberA', 'program_id': 'p-$memberA', 'title': title,
        'week_number': 1, 'day_of_week': _days[DateTime.now().weekday - 1],
        'sort_order': 0, 'estimated_minutes': 45,
        'exercises': [
          {'instance_id': instanceId, 'name': exercise, 'sets': 2, 'reps': 5,
           'rest_seconds': 60},
        ],
      };

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    // A's program: one training day, today's.
    server.rows['workout_program_assignments:$memberA'] = [
      {
        'id': 'as-$memberA', 'client_id': memberA, 'coach_id': 'coach',
        'program_id': 'p-$memberA', 'status': 'active', 'current_week': 1,
        'start_date': DateTime.now().toIso8601String().substring(0, 10),
        'assigned_at': '2026-01-01T00:00:00Z',
      }
    ];
    server.rows['program_workouts:$memberA'] = [day(_program, 'Barbell Squat', 'i1')];
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      memberPrefersMetricProvider.overrideWithValue(true),
      // The hub's own chrome.
      notificationsStreamProvider.overrideWith((ref) => const AsyncData([])),
      assignedCoachProvider.overrideWith((ref) async => null),
    ]);
    c.listen(restoringUserIdProvider, (_, __) {});
  });

  tearDown(() => c.dispose());

  Future<void> settle(WidgetTester t, [int n = 12]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mountHub(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 7000);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const TrainHubScreen()),
      GoRoute(path: '/active-workout', builder: (_, __) => const Text('at the Zone')),
      GoRoute(path: '/workout-detail', builder: (_, __) => const WorkoutDetailScreen()),
      for (final p in ['/home', '/train', '/workouts'])
        GoRoute(path: p, builder: (_, __) => Text('at $p')),
    ]);
    addTearDown(router.dispose);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
    t.takeException(); // the surrounding screens' own layout at this size
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// A session open for today's day, holding the swapped workout.
  void openSessionWithSwap() => server.seedSession(memberA,
      workoutId: 'pw-$memberA', title: _program,
      snapshot: day(_snapshot, 'Goblet Squat', 'swap-1'));

  final beginSession = find.text('Begin session');

  group("the Train hub's Begin session", () {
    testWidgets("with a session open for the day: the Zone gets the session's own workout",
        (t) async {
      openSessionWithSwap();
      await mountHub(t);
      expect(beginSession, findsOneWidget);
      await t.tap(beginSession);
      await settle(t);
      expect(find.text('at the Zone'), findsOneWidget);
      expect(c.read(selectedWorkoutProvider)?.title, _snapshot,
          reason: "THE defect: the program's workout was handed to the Zone, so the "
              'swap and its logged sets had nowhere to go');
      expect(c.read(selectedWorkoutProvider)?.exercises.single.exercise.name, 'Goblet Squat');
      await close(t);
    });

    testWidgets('control: with no session open, the program day is started', (t) async {
      await mountHub(t);
      await t.tap(beginSession);
      await settle(t);
      expect(find.text('at the Zone'), findsOneWidget);
      expect(c.read(selectedWorkoutProvider)?.title, _program);
      await close(t);
    });
  });

  group("the workout review's Begin session", () {
    /// Opens the review from the hub's This-week row (not its hero card).
    Future<void> openReview(WidgetTester t) async {
      await mountHub(t);
      await t.tap(find.descendant(
          of: find.byType(WeekRowTile), matching: find.text(_program)));
      await settle(t);
      expect(find.byType(WorkoutDetailScreen), findsOneWidget);
      // The review is of the program's day, as the row selected it.
      expect(c.read(selectedWorkoutProvider)?.title, _program);
    }

    testWidgets("with a session open for the day: the Zone gets the session's own workout",
        (t) async {
      openSessionWithSwap();
      await openReview(t);
      await t.tap(beginSession);
      await settle(t);
      expect(find.text('at the Zone'), findsOneWidget);
      expect(c.read(selectedWorkoutProvider)?.title, _snapshot,
          reason: "THE defect: the review went to the Zone with the program's workout");
      expect(c.read(selectedWorkoutProvider)?.exercises.single.exercise.name, 'Goblet Squat');
      await close(t);
    });

    testWidgets('control: with no session open, the reviewed day is started', (t) async {
      await openReview(t);
      await t.tap(beginSession);
      await settle(t);
      expect(find.text('at the Zone'), findsOneWidget);
      expect(c.read(selectedWorkoutProvider)?.title, _program);
      await close(t);
    });
  });

  test('guard: every Zone entry in the hub and the review binds the open session', () {
    // Each `context.go('/active-workout')` in these two files follows a call
    // that binds an open session: `selectWorkoutForZone` (Begin session) or
    // `bindSessionToSelectedWorkout` (the hub's Resume).
    for (final p in [
      'lib/features/workout/presentation/train_hub_screen.dart',
      'lib/features/workout/presentation/workout_detail_screen.dart',
    ]) {
      final src = File(p).readAsStringSync();
      final gos = "context.go('/active-workout')".allMatches(src).toList();
      expect(gos, isNotEmpty, reason: p);
      for (final go in gos) {
        final before = src.substring((go.start - 1000).clamp(0, go.start), go.start);
        expect(
            before.contains('selectWorkoutForZone(') ||
                before.contains('bindSessionToSelectedWorkout('),
            isTrue,
            reason: '$p:${'\n'.allMatches(src.substring(0, go.start)).length + 1} '
                'goes to the Zone without binding the open session');
      }
    }
  });
}
