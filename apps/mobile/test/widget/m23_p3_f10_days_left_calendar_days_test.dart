import 'dart:convert';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/activity/presentation/activity_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/dashboard_provider.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 23 · P3 · F-10 (category-1 part only): "N days left" undercounted.
//
// `Challenge.daysLeft` was `endDate.difference(DateTime.now()).inDays`, and
// Activity's challenge rows inlined the same. `endDate` is the end DAY's
// local midnight (`end_date` is a `date`), so at 10:00 on Dec 9 a challenge
// ending Dec 10 read "0 days left" — and across the spring-forward night a
// 23-hour day lost one more.
//
// The count is now taken in calendar days, from the member's local today to
// the end day, as BK-3's `challengeStatusOn` reads the days. What "left"
// counts is unchanged (exclusive of today: the end day itself reads 0);
// whether it should include today is wording and stays with the owner.
//
// MOCKED: the clock (`localDayClock`); for Activity, its providers (as in
// activity_fit_targets_test.dart) and a Supabase that answers every read [].

Challenge _challenge(DateTime end, {String id = 'ch-1'}) => Challenge(
      id: id,
      title: 'Push week',
      description: '',
      type: ChallengeType.steps,
      status: ChallengeStatus.active,
      startDate: DateTime(2026, 11, 1),
      endDate: end,
      targetValue: 20,
      unit: 'sessions',
      myProgress: 4,
      participantCount: 12,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: false,
      coachName: 'Sam',
      emoji: '🏆',
    );

void _clockAt(DateTime t) {
  localDayClock = () => t;
  addTearDown(() => localDayClock = DateTime.now);
}

class _Rest extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

Future<void> _showActivity(WidgetTester t, Challenge c) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(390, 9000);
  addTearDown(t.view.reset);
  final router = GoRouter(initialLocation: '/activity', routes: [
    GoRoute(path: '/activity', builder: (_, __) => const ActivityScreen()),
    GoRoute(path: '/challenges', builder: (_, __) => const SizedBox()),
  ]);
  addTearDown(router.dispose);
  final container = ProviderContainer(overrides: [
    currentUserProvider.overrideWith((ref) => null),
    currentFirstNameProvider.overrideWithValue('Sam'),
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    confirmedCurrentProfileProvider.overrideWithValue(null),
    liveChallengesProvider.overrideWith((ref) async => [c]),
    liveGroupsProvider.overrideWith((ref) async => const []),
    assignedWorkoutsProvider.overrideWith((ref) async => const []),
    streakProvider.overrideWith((ref) async => 0),
    monthScoresProvider.overrideWith((ref) async => const []),
    weekScoresProvider.overrideWith((ref) async => const []),
    todayNutritionProvider.overrideWith((ref) async => const {}),
    upcomingClassesProvider.overrideWith((ref) async => const []),
    upcomingEventsProvider.overrideWith((ref) async => const []),
  ]);
  addTearDown(container.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
      container: container, child: MaterialApp.router(routerConfig: router)));
  // The bell loops for ever: never pumpAndSettle.
  for (var i = 0; i < 24; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _unmountActivity(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 5));
}

void main() {
  setUpAll(() async {
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Rest(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  // On the real clock: the old getter read DateTime.now() directly, so these
  // are the fail-first cases (a few minutes either side of midnight aside).
  DateTime day(int fromToday) {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day + fromToday);
  }

  group('Challenge.daysLeft counts calendar days (real clock)', () {
    test('ending tomorrow: 1 day left', () {
      expect(_challenge(day(1)).daysLeft, 1,
          reason: 'THE defect: under 24 hours to the end day\'s midnight '
              'read 0');
    });

    test('ending in 9 days: 9 days left', () {
      expect(_challenge(day(9)).daysLeft, 9,
          reason: 'THE defect: 8 days and some hours read 8');
    });

    test('control: exclusive as before — ending today reads 0', () {
      expect(_challenge(day(0)).daysLeft, 0);
    });

    test('control: ended yesterday reads -1, as before (callers clamp)', () {
      expect(_challenge(day(-1)).daysLeft, -1);
    });
  });

  // Pinned with the app's clock (`localDayClock`), which the fixed getter
  // reads through `localNow()`. The old getter did not read it, so these are
  // after-fix pins, not fail-first cases.
  group('Challenge.daysLeft counts calendar days (app clock)', () {
    test('10:00 on Dec 9, ending Dec 10: 1 day left', () {
      _clockAt(DateTime(2026, 12, 9, 10));
      expect(_challenge(DateTime(2026, 12, 10)).daysLeft, 1);
    });

    test('23:30 on Dec 1, ending Dec 10: 9 days left', () {
      _clockAt(DateTime(2026, 12, 1, 23, 30));
      expect(_challenge(DateTime(2026, 12, 10)).daysLeft, 9);
    });

    test('across the spring-forward night: a 23-hour day is still a day', () {
      // America/New_York springs forward on 2027-03-14; elsewhere this is an
      // ordinary day and must read the same.
      // M24 · M23-CL-N2: so this case catches a return to local-midnight
      // subtraction ONLY when run in a zone that springs forward that night
      // (e.g. TZ=America/New_York). Under UTC, CI's default, it passes either
      // way: the M23 mutant survived there. A TZ run in the gate is M22-R36.
      _clockAt(DateTime(2027, 3, 13, 9));
      expect(_challenge(DateTime(2027, 3, 15)).daysLeft, 2);
      _clockAt(DateTime(2027, 3, 14, 9));
      expect(_challenge(DateTime(2027, 3, 15)).daysLeft, 1);
    });

    test('exclusive as before: the end day itself reads 0', () {
      _clockAt(DateTime(2026, 12, 10, 0, 1));
      expect(_challenge(DateTime(2026, 12, 10)).daysLeft, 0);
      _clockAt(DateTime(2026, 12, 10, 23, 59));
      expect(_challenge(DateTime(2026, 12, 10)).daysLeft, 0);
    });

    test('after the end day it is negative, as before (callers clamp)', () {
      _clockAt(DateTime(2026, 12, 11, 10));
      expect(_challenge(DateTime(2026, 12, 10)).daysLeft, -1);
    });

    test('midnight to midnight is unchanged', () {
      _clockAt(DateTime(2026, 12, 3));
      expect(_challenge(DateTime(2026, 12, 10)).daysLeft, 7);
    });
  });

  group('what the member reads (real clock)', () {
    testWidgets('the challenge card: ending tomorrow is "1 day left"',
        (t) async {
      await t.binding.setSurfaceSize(const Size(500, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
          child: MaterialApp(
              home: Scaffold(
                  body: ChallengeCard(
                      challenge: _challenge(day(1)), index: 0)))));
      await t.pump(const Duration(seconds: 2)); // the entrance animation
      expect(find.text('Push week'), findsOneWidget, reason: 'premise');
      expect(find.text('1 day left'), findsOneWidget,
          reason: 'THE defect: "0 days left" with two active days to run');
    });

    testWidgets('Activity\'s challenge row: ending tomorrow is "1 day left"',
        (t) async {
      await _showActivity(t, _challenge(day(1)));
      expect(find.text('Push week'), findsOneWidget, reason: 'premise');
      expect(find.text('1 day left'), findsOneWidget,
          reason: 'THE defect: "0 days left" with two active days to run');
      expect(find.text('0 days left'), findsNothing);
      await _unmountActivity(t);
    });
  });
}
