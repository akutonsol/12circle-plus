import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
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

// Mission 17 · M17-004c · End, "+30s" pressed while it is closing the session,
// and another workout open by the time it has.
//
// End notes the rest running when it is pressed and, if another workout is
// open once the session is closed, stops that rest only — the other workout's
// own rest is kept (WR-3 review P3-3, which made a CHARGE keep the rest's
// identity). "+30s" does not: `extendRest` builds a new [RestTimerState], so
// End no longer knew the rest it had noted, and the ended workout's rest kept
// running — past zero, sounding the siren and charging −5s — over the next
// workout. Both of extendRest's paths are covered: a running rest (more time)
// and an overrun one (a fresh rest from now).
//
// What is NOT changed: an extended rest is still a different rest for the
// overtime charges (m16_rest_overtime_accounting_test: "extending an overrun
// starts a new rest with a fresh budget"). The pure rule is in
// test/unit/m17_rest_extended_identity_test.dart.
//
// Harness as workout_zone_belongs_to_its_member_test.dart: the real screen,
// the real auth client and services, a fake network (MOCKED: network only).
// HOW TO SEE IT FAIL: active_workout_screen.dart and workout_provider.dart
// from cplus-run/mission17/before_copies/m17004c/
// (failfirst/m17_m17004c_prefix.log).

final _aWorkout = WorkoutService().getSampleWorkouts().first;
final _bWorkout = WorkoutService().getSampleWorkouts()[1];

void main() {
  late WorkoutMembersServer server;
  late ProviderContainer c;
  late GoRouter router;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      memberPrefersMetricProvider.overrideWithValue(true),
    ]);
    c.listen(restoringUserIdProvider, (_, __) {});
  });

  tearDown(() => c.dispose());

  Future<void> settle(WidgetTester t, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> aTrains(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    router = GoRouter(initialLocation: '/active-workout', routes: [
      ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
        GoRoute(path: '/home', builder: (_, __) => const Text('home screen')),
        GoRoute(
            path: '/active-workout',
            builder: (_, __) => const ActiveWorkoutScreen()),
      ]),
    ]);
    addTearDown(router.dispose);
    c.read(selectedWorkoutProvider.notifier).state = _aWorkout;
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
    await t.tap(find.textContaining('Warmed Up'));
    await settle(t);
    expect(server.sessions.where((r) => r['user_id'] == memberA), hasLength(1),
        reason: "premise: A's session is open");
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Workout another(String id) => Workout(
      id: id,
      title: 'Second of A',
      description: '',
      estimatedDuration: 20,
      difficulty: 'x',
      category: 'Strength',
      exercises: _bWorkout.exercises);

  /// End pressed over [rest], held at the server; [during] runs while it is
  /// held; then another workout is opened and the server answers.
  Future<void> endOver(WidgetTester t, RestTimerState rest,
      {required Future<void> Function() during}) async {
    await aTrains(t);
    c.read(restTimerProvider.notifier).state = rest;
    await t.pump();
    final hold =
        server.holds['PATCH workout_sessions:$memberA'] = Completer<void>();
    await t.tap(find.bySemanticsLabel('End session'));
    await settle(t, 5);
    await t.tap(find.text('End Workout'));
    await settle(t, 3);
    await during();
    router.go('/home');
    await settle(t);
    c.read(selectedWorkoutProvider.notifier).state = another('w2');
    hold.complete();
    await settle(t);
    expect(server.sessions.single['status'], 'abandoned',
        reason: 'premise: A ended it');
  }

  Future<void> extend(WidgetTester t, RestTimerState rest) async {
    await t.tap(find.bySemanticsLabel('Add 30 seconds'));
    await t.pump();
    final now = c.read(restTimerProvider);
    expect(now, isNotNull, reason: 'premise: the rest runs on');
    expect(now!.isSameRest(rest), isFalse,
        reason: 'premise: "+30s" gave a new rest (charges start over)');
  }

  testWidgets(
      'a running rest given +30s while End closes the session stops with it',
      (t) async {
    final rest =
        RestTimerState(DateTime.now().add(const Duration(seconds: 40)), 60);
    await endOver(t, rest, during: () async {
      await extend(t, rest);
      expect(c.read(restTimerProvider)!.total, 90,
          reason: 'premise: added to the end');
    });
    expect(c.read(restTimerProvider), isNull,
        reason:
            "THE defect: the ended workout's rest, extended, ran on over the next one");
    await close(t);
  });

  testWidgets(
      'an overrun rest given +30s while End closes the session stops with it',
      (t) async {
    final rest =
        RestTimerState(DateTime.now().subtract(const Duration(seconds: 5)), 60);
    await endOver(t, rest, during: () async {
      await extend(t, rest);
      expect(c.read(restTimerProvider)!.total, 30,
          reason: 'premise: a fresh 30 s from now');
    });
    expect(c.read(restTimerProvider), isNull,
        reason:
            "THE defect: the ended workout's rest, extended, would sound over the next one");
    await close(t);
  });

  testWidgets('extended twice: still the ended workout\'s rest', (t) async {
    final rest =
        RestTimerState(DateTime.now().add(const Duration(seconds: 40)), 60);
    await endOver(t, rest, during: () async {
      await extend(t, rest);
      await t.tap(find.bySemanticsLabel('Add 30 seconds'));
      await t.pump();
      expect(c.read(restTimerProvider)!.total, 120, reason: 'premise');
    });
    expect(c.read(restTimerProvider), isNull, reason: 'THE defect');
    await close(t);
  });

  testWidgets(
      'control: a rest of the other workout, started meanwhile, is kept',
      (t) async {
    final rest =
        RestTimerState(DateTime.now().add(const Duration(seconds: 40)), 60);
    final theirs =
        RestTimerState(DateTime.now().add(const Duration(seconds: 80)), 90);
    await endOver(t, rest, during: () async {
      c.read(restTimerProvider.notifier).state = theirs;
      await t.pump();
    });
    expect(c.read(restTimerProvider)?.isSameRest(theirs), isTrue,
        reason: "another workout's own rest is not the ended one's");
    await close(t);
  });

  testWidgets('control: another rest started meanwhile, then extended, is kept',
      (t) async {
    final rest =
        RestTimerState(DateTime.now().add(const Duration(seconds: 40)), 60);
    final theirs =
        RestTimerState(DateTime.now().add(const Duration(seconds: 80)), 90);
    await endOver(t, rest, during: () async {
      c.read(restTimerProvider.notifier).state = theirs;
      await t.pump();
      await extend(t, theirs);
    });
    expect(c.read(restTimerProvider), isNotNull,
        reason: "an extension of another rest is not the ended one's");
    expect(c.read(restTimerProvider)!.total, 120);
    await close(t);
  });

  testWidgets(
      'control: no other workout open, the extended rest stops as before',
      (t) async {
    final rest =
        RestTimerState(DateTime.now().add(const Duration(seconds: 40)), 60);
    await aTrains(t);
    c.read(restTimerProvider.notifier).state = rest;
    await t.pump();
    final hold =
        server.holds['PATCH workout_sessions:$memberA'] = Completer<void>();
    await t.tap(find.bySemanticsLabel('End session'));
    await settle(t, 5);
    await t.tap(find.text('End Workout'));
    await settle(t, 3);
    await extend(t, rest);
    hold.complete();
    await settle(t);
    expect(server.sessions.single['status'], 'abandoned');
    expect(c.read(restTimerProvider), isNull);
    await close(t);
  });
}
