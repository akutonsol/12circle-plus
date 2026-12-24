import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/train_hub_screen.dart';
import 'package:circle_fitness/features/workout/presentation/workout_detail_screen.dart';
import 'package:circle_fitness/features/workout/presentation/workout_list_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, signInAs;
import '../support/workout_members_server.dart';

// Mission 17 · UX-16 · the workout screens at large text.
//
// Found by a fit-matrix sweep of Train, Workouts, a workout's review and the
// Workout Zone (probe and log: cplus-run/mission17/wkfit/). The review fits
// all 16 cases; the others overflowed at 14 places, three of them already at
// 1× in the test font:
//  * Train: the "TRAIN" title row, the muscle-group tiles (a fixed 72 dp
//    square; the label was also cut to five letters: "SHOUL"), the
//    "ALL EXERCISES / BROWSE ALL" row, an exercise card's muscle · equipment
//    line;
//  * Workouts: the title row, "Generate AI Workout", "EXERCISE LIBRARY", the
//    "MY PROGRAM" badge, a program card (its START button, its "N exercises ·
//    ~N min" line), a sample card's exercises · kcal line;
//  * the Workout Zone: its top bar (the timer pill), the Sets Done /
//    Exercises / Est. Kcal summary, the Finish button.
// Now titles wrap, lines wrap, buttons grow and their labels wrap, the timer
// goes under the title and the summary under itself when they do not fit,
// the tiles take their label's size and show it whole, and each tile is a
// button that says whether it is selected. Nothing is shrunk.
//
// Harness: the WorkoutMembersServer of workout_is_only_its_members_to_start
// (member A, a program with today's workout). MOCKED.
// HOW TO SEE IT FAIL: the three files in
// cplus-run/mission17/before_copies/ux16/ (failfirst/m17_ux16_prefix.log).

const _a = 'Leg Day of A';
const _days = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

void main() {
  late WorkoutMembersServer server;
  late ProviderContainer c;
  late GoRouter router;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  void assign(String uid, String title) {
    final now = DateTime.now();
    server.rows['workout_program_assignments:$uid'] = [
      {
        'id': 'as-$uid',
        'client_id': uid,
        'coach_id': 'coach',
        'program_id': 'p-$uid',
        'status': 'active',
        'current_week': 1,
        'start_date': now.toIso8601String().substring(0, 10),
        'assigned_at': '2026-01-01T00:00:00Z',
      }
    ];
    server.rows['program_workouts:$uid'] = [
      {
        'id': 'pw-$uid',
        'program_id': 'p-$uid',
        'title': title,
        'week_number': 1,
        'day_of_week': _days[now.weekday - 1],
        'sort_order': 0,
        'estimated_minutes': 45,
        'exercises': [
          {
            'instance_id': 'i1',
            'name': 'Barbell Back Squat',
            'sets': 3,
            'reps': 5,
            'rest_seconds': 90
          },
          {
            'instance_id': 'i2',
            'name': 'Romanian Deadlift',
            'sets': 3,
            'reps': 8,
            'rest_seconds': 90
          },
        ],
      }
    ];
  }

  setUp(() async {
    server.reset();
    setFailureSink((_) {});
    await signInAs(memberA);
    assign(memberA, _a);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      memberPrefersMetricProvider.overrideWithValue(true),
      notificationsStreamProvider.overrideWith((ref) => const AsyncData([])),
      assignedCoachProvider.overrideWith((ref) async => null),
    ]);
    c.listen(restoringUserIdProvider, (_, __) {});
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  Future<void> settle(WidgetTester t, [int n = 12]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester t, Widget screen) async {
    router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => screen),
      GoRoute(
          path: '/active-workout',
          builder: (_, __) => const ActiveWorkoutScreen()),
      GoRoute(
          path: '/workout-detail',
          builder: (_, __) => const WorkoutDetailScreen()),
      for (final p in ['/home', '/train', '/workouts'])
        GoRoute(path: p, builder: (_, __) => Text('at $p')),
    ]);
    addTearDown(router.dispose);
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder zone() => find.byType(ActiveWorkoutScreen);

  /// Today's workout, begun from its review. [seen] is emptied just before
  /// the Zone is first drawn: a Flex reports an overflow once, when it is
  /// painted, and Train's own (the test above) are not the Zone's.
  Future<void> openZone(WidgetTester t, [List<String>? seen]) async {
    await mount(t, const TrainHubScreen());
    // At large text the week row is further down than the list has built.
    await t.dragUntilVisible(
        find.text(_a).last, find.byType(TrainHubScreen), const Offset(0, -200));
    await t.ensureVisible(find.text(_a).last);
    await t.tap(find.text(_a).last);
    await settle(t);
    expect(find.byType(WorkoutDetailScreen), findsOneWidget,
        reason: 'premise: the review');
    await t.dragUntilVisible(find.text('Begin session'),
        find.byType(WorkoutDetailScreen), const Offset(0, -200));
    await t.ensureVisible(find.text('Begin session'));
    seen?.clear();
    await t.tap(find.text('Begin session'));
    await settle(t);
    expect(zone(), findsOneWidget, reason: 'premise: the Workout Zone');
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      // Tall: every part of the screen is laid out and painted.
      testWidgets('$w dp at ${s}x: Train fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 3, s);
        await mount(t, const TrainHubScreen());
        expect(find.text('TRAIN'), findsOneWidget, reason: 'premise');
        final hub = find.byType(TrainHubScreen);
        expect(overflowsIn(t, seen, hub), isEmpty,
            reason: 'THE defect: the title row, the muscle tiles, the '
                'exercises header or an exercise card overflowed');
        expectTextNotShrunk(t, hub, s);
        // M17 · UX-48: and no chip's words cut off by its strip.
        expectStripTextNotClipped(t, hub);
        // M17 · UX-50: nor any text's, anywhere on the screen.
        expectNoTextClipped(t, hub);
        // M17 · UX-49: nor the session button's (from 1.3x on 320 dp).
        expectTextNotClipped(t, find.text('Begin session'));
        await close(t);
      });

      testWidgets('$w dp at ${s}x: Workouts fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 3, s);
        await mount(t, const WorkoutListScreen());
        expect(find.text(_a), findsOneWidget, reason: 'premise');
        final list = find.byType(WorkoutListScreen);
        expect(overflowsIn(t, seen, list), isEmpty,
            reason: 'THE defect: a header, a button, a badge or a card '
                'overflowed');
        expectTextNotShrunk(t, list, s);
        // M17 · UX-48: and no chip's words cut off by its strip.
        expectStripTextNotClipped(t, list);
        // M17 · UX-50: nor any text's, anywhere on the screen.
        expectNoTextClipped(t, list);
        await close(t);
      });

      testWidgets('$w dp at ${s}x: the Workout Zone fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 3, s);
        await openZone(t, seen);
        expect(overflowsIn(t, seen, zone()), isEmpty,
            reason: 'THE defect: the top bar, the summary or the Finish '
                'button overflowed');
        expectTextNotShrunk(t, zone(), s);
        // M17 · UX-48: and no chip's words cut off by its strip.
        expectStripTextNotClipped(t, zone(),
            // Mission 18 · R4-F3: active_workout_screen.dart has no
            // horizontal list.
            noStripReason: 'the Workout Zone has no strip');
        // M17 · UX-50: nor any text's, anywhere on the screen.
        expectNoTextClipped(t, zone());
        await close(t);
      });
    }
  }

  testWidgets(
      'every muscle group is named whole, and is a button that says '
      'which is selected', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    final handle = t.ensureSemantics();
    await mount(t, const TrainHubScreen());
    // The tiles' own strip, held by its widget: its first tile scrolls away.
    final strip = find.byWidget(t.widget(find
        .ancestor(of: find.text('ALL'), matching: find.byType(Scrollable))
        .first));
    for (final name in [
      'ALL',
      'CHEST',
      'BACK',
      'LEGS',
      'CORE',
      'SHOULDERS',
      'ARMS'
    ]) {
      final label = find.text(name);
      await t.scrollUntilVisible(label, 60, scrollable: strip);
      expect(label, findsOneWidget, reason: 'THE defect: "SHOUL"');
      final node = t.getSemantics(label);
      expect(node.flagsCollection.isButton, isTrue,
          reason: 'THE defect: a tile was not named as a button');
      expect(node.flagsCollection.isSelected == Tristate.isTrue, name == 'ALL',
          reason: 'only the selected tile says so');
    }
    handle.dispose();
    await close(t);
  });

  testWidgets(
      'control: at 1x on 390 dp Train\'s title and its buttons share a '
      'row, and the tiles are 72 dp tall, all one width', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await mount(t, const TrainHubScreen());
    final title = t.getRect(find.text('TRAIN'));
    final history = t.getRect(find.byTooltip('History'));
    expect((title.center.dy - history.center.dy).abs(), lessThan(2));
    // The width is 72 dp or the longest label's ("SHOULDERS": wider than 72
    // in the test font, about 74 in a phone's), the same for every tile.
    final sizes = [
      for (final name in ['ALL', 'CHEST', 'BACK'])
        t.getSize(find
            .ancestor(
                of: find.text(name), matching: find.byType(AnimatedContainer))
            .first),
    ];
    for (final size in sizes) {
      expect(size.height, 72);
      expect(size.width, greaterThanOrEqualTo(72));
      expect(size.width, sizes.first.width);
    }
    await close(t);
  });

  testWidgets(
      'control: at 1x on 390 dp the Zone\'s summary is one row and '
      'Finish is 52 dp', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await openZone(t);
    final done = t.getRect(find.text('Sets Done'));
    final kcal = t.getRect(find.text('Est. Kcal'));
    expect((done.center.dy - kcal.center.dy).abs(), lessThan(1));
    final finish = find.ancestor(
        of: find.textContaining('Finish Early'),
        matching: find.byType(ElevatedButton));
    expect(t.getSize(finish).height, 52);
    await close(t);
  });

  // UX-21: Train's and Workouts' header lines keep their buttons at the right
  // edge at normal size.
  testWidgets(
      'control (UX-21): at 1x the spread lines reach the right edge, '
      'on Train (390 dp) and Workouts (860 dp)', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await mount(t, const TrainHubScreen());
    expectSpreadsReachTheEdge(t, find.byType(TrainHubScreen));
    await close(t);
    // Workouts' header is two lines at 390 dp in the test font (about twice
    // as wide as a phone's): 860 dp here is about 430 on a phone.
    fitWindow(t, 860, 844 * 3, 1.0);
    await mount(t, const WorkoutListScreen());
    expectSpreadsReachTheEdge(t, find.byType(WorkoutListScreen));
    await close(t);
  });

  // M17 · UX-49: Begin session keeps its 52 dp at normal text.
  testWidgets('control (390 dp, 1x): Begin session is 52 dp tall', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await mount(t, const TrainHubScreen());
    final label = find.text('Begin session');
    expect(label, findsOneWidget, reason: 'premise');
    final button =
        find.ancestor(of: label, matching: find.byType(Container)).first;
    expect(t.getSize(button).height, 52);
    expectWholeOnOneLine(t, label);
    await close(t);
  });

  // M17 · UX-50: the search fields keep their 50 dp at normal text.
  for (final (name, screen) in [
    ('Train', const TrainHubScreen() as Widget),
    ('Workouts', const WorkoutListScreen() as Widget),
  ]) {
    testWidgets('control (390 dp, 1x): $name search field is 50 dp', (t) async {
      fitWindow(t, 390, 844 * 3, 1.0);
      await mount(t, screen);
      final search = find
          .ancestor(
              of: find.byType(TextField), matching: find.byType(Container))
          .first;
      expect(t.getSize(search).height, 50);
      await close(t);
    });
  }
}
