import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/widgets/app_top_nav.dart'
    show greetingForNow;
import 'package:circle_fitness/features/activity/presentation/activity_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/dashboard_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/directory_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// M18 BK-5, BK-8, BK-10 · Activity (and, for BK-8, the Directory's copy of
// the same Upcoming panel).
//
//   BK-5  the Performance card drew "▲ 0 pts vs last week" for a week it did
//         not know (failed, or still reading), kept 0 when the week answered
//         after the month, and vanished without a word when the month failed.
//   BK-8  the Upcoming panel told an online class "9999 spots": online
//         classes are stored with max_capacity 9999, and the class screen
//         itself calls them "Online".
//   BK-10 the header greeted "Good Morning" at every hour; the app's top bar
//         greets by the hour (greetingForNow).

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

final _online = <String, dynamic>{
  'id': 'k2',
  'title': 'Online Mobility Flow',
  'max_capacity': 9999,
  'is_online': true,
  'scheduled_at': '2030-01-02T18:00:00Z',
};
final _studio = <String, dynamic>{
  'id': 'k1',
  'title': 'Reformer Pilates',
  'max_capacity': 20,
  'is_online': false,
  'scheduled_at': '2030-01-02T10:00:00Z',
};

GoRouter _router() => GoRouter(initialLocation: '/activity', routes: [
      GoRoute(path: '/activity', builder: (_, __) => const ActivityScreen()),
      for (final p in [
        '/challenges',
        '/community',
        '/nutrition',
        '/profile',
        '/messages',
        '/train',
        '/notification-preferences',
        '/appointments',
        '/directory',
      ])
        GoRoute(path: p, builder: (_, __) => Scaffold(body: Text('AT $p'))),
    ]);

Future<void> _settle(WidgetTester t) async {
  // The bell loops for ever: never pumpAndSettle.
  for (var i = 0; i < 24; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _show(
  WidgetTester t, {
  FutureOr<List<Map<String, dynamic>>> Function()? month,
  FutureOr<List<Map<String, dynamic>>> Function()? week,
  List<Challenge> challenges = const [],
  ChallengeNotifier Function()? notifier,
}) async {
  fitWindow(t, 390, 4000, 1);
  final c = ProviderContainer(overrides: [
    currentUserProvider.overrideWith((ref) => null),
    currentFirstNameProvider.overrideWithValue('Sam'),
    tableTickerProvider.overrideWith((ref, _) => Stream.value(0)),
    confirmedCurrentProfileProvider.overrideWithValue(null),
    liveChallengesProvider.overrideWith((ref) async => challenges),
    if (notifier != null)
      challengeNotifierProvider.overrideWith((ref) => notifier()),
    liveGroupsProvider.overrideWith((ref) async => const []),
    assignedWorkoutsProvider.overrideWith((ref) async => const []),
    streakProvider.overrideWith((ref) async => 3),
    monthScoresProvider
        .overrideWith((ref) async => (month ?? () => const [])()),
    weekScoresProvider.overrideWith((ref) async => (week ?? () => const [])()),
    todayNutritionProvider.overrideWith((ref) async => const {}),
    upcomingClassesProvider.overrideWith((ref) async => [_studio, _online]),
    upcomingEventsProvider.overrideWith((ref) async => const []),
  ]);
  addTearDown(c.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
      container: c, child: MaterialApp.router(routerConfig: _router())));
  await _settle(t);
}

Future<void> _unmount(WidgetTester t) async {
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

  group('BK-10 greeting', () {
    testWidgets('the header greets by the hour, as the top bar does',
        (t) async {
      await _show(t);
      expect(find.text('Good Morning'), findsNothing,
          reason: 'THE defect: a literal "Good Morning" at every hour');
      // M18 · FT-6: one of the three greetings, whatever the hour (a run that
      // straddles 12:00 or 17:00 cannot fail falsely) …
      final shown = ['Good morning', 'Good afternoon', 'Good evening']
          .where((g) => find.text(g).evaluate().isNotEmpty)
          .toList();
      expect(shown, hasLength(1));
      await _unmount(t);
    });

    // … and the hour decides it, on the same function the top bar uses.
    test('greetingForNow follows the hour', () {
      DateTime at(int h, [int m = 0]) => DateTime(2026, 12, 7, h, m);
      expect(greetingForNow(at(0)), 'Good morning');
      expect(greetingForNow(at(11, 59)), 'Good morning');
      expect(greetingForNow(at(12)), 'Good afternoon');
      expect(greetingForNow(at(16, 59)), 'Good afternoon');
      expect(greetingForNow(at(17)), 'Good evening');
      expect(greetingForNow(at(23, 59)), 'Good evening');
    });

    test('source: Activity takes its greeting from greetingForNow', () {
      final src =
          File('lib/features/activity/presentation/activity_screen.dart')
              .readAsStringSync();
      expect(src, contains('final hello = greetingForNow();'));
      expect(RegExp(r"'Good (M|m)orning'").hasMatch(src), isFalse,
          reason: 'no literal greeting on Activity');
    });
  });

  group('BK-8 an online class is "Online", not "9999 spots"', () {
    testWidgets('Activity\'s Upcoming panel', (t) async {
      await _show(t);
      await t.tap(find.byIcon(Icons.notifications_outlined).first);
      await _settle(t);
      expect(find.text('Online Mobility Flow'), findsOneWidget);
      expect(find.textContaining('9999'), findsNothing);
      expect(find.text('Online'), findsOneWidget);
      expect(find.text('20 spots'), findsOneWidget,
          reason: 'control: an in-person class still counts its places');
      await _unmount(t);
    });

    testWidgets('the Directory\'s Upcoming panel (the same panel)', (t) async {
      await t.binding.setSurfaceSize(const Size(500, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
        overrides: [
          upcomingClassesProvider
              .overrideWith((ref) async => [_studio, _online]),
          upcomingEventsProvider.overrideWith((ref) async => const []),
        ],
        child: const MaterialApp(home: DirectoryScreen()),
      ));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.byIcon(Icons.notifications_outlined).first);
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.textContaining('9999'), findsNothing);
      expect(find.text('Online'), findsOneWidget);
      expect(find.text('20 spots'), findsOneWidget);
      await _unmount(t);
    });
  });

  group('BK-5 Performance: an unknown week is not "0 pts"', () {
    testWidgets('the week answered, the month empty (the first of a month)',
        (t) async {
      await _show(t,
          week: () => [
                {'total_score': 80},
                {'total_score': 40},
              ]);
      expect(find.text('40 pts vs last week'), findsOneWidget,
          reason: 'THE defect: the animation never started, so it read 0');
      expect(find.byIcon(Icons.arrow_downward_rounded), findsOneWidget);
      await _unmount(t);
    });

    testWidgets('the week failed: no figure, no arrow', (t) async {
      await _show(t,
          month: () => [
                {'total_score': 50, 'workout_points': 10},
              ],
          week: () => throw const SocketException('offline'));
      expect(find.text('0 pts vs last week'), findsNothing,
          reason: 'THE defect: a green "▲ 0" for a week not known');
      expect(find.text('— pts vs last week'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_upward_rounded), findsNothing);
      expect(find.byIcon(Icons.arrow_downward_rounded), findsNothing);
      await _unmount(t);
    });

    testWidgets('the week answers AFTER the month: its figure shows',
        (t) async {
      final gate = Completer<List<Map<String, dynamic>>>();
      await _show(t,
          month: () => [
                {'total_score': 50, 'workout_points': 10},
              ],
          week: () => gate.future);
      // M18 · FT-10: while the week is still reading it is unknown, not 0.
      expect(find.text('— pts vs last week'), findsOneWidget);
      expect(find.text('0 pts vs last week'), findsNothing);
      gate.complete([
        {'total_score': 10},
        {'total_score': 70},
      ]);
      await _settle(t);
      expect(find.text('60 pts vs last week'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_upward_rounded), findsOneWidget);
      await _unmount(t);
    });

    testWidgets('the month failed: the card says so instead of vanishing',
        (t) async {
      await _show(t, month: () => throw const SocketException('offline'));
      expect(find.textContaining('your monthly score'), findsOneWidget);
      await _unmount(t);
    });
  });

  // M18 · FT-10 (PT-8): Activity's Join is the third caller of
  // `joinChallenge` (`if (ok == null) return;`).
  group('PT-8 Activity: a second Join tap while the first is sent', () {
    testWidgets('says nothing', (t) async {
      final svc = _HeldJoin();
      final ch = Challenge(
          id: 'ch-1',
          title: 'Ten K Steps',
          description: 'Walk',
          type: ChallengeType.steps,
          status: ChallengeStatus.active,
          startDate: DateTime.now().subtract(const Duration(days: 3)),
          endDate: DateTime.now().add(const Duration(days: 10)),
          targetValue: 10000,
          unit: 'steps',
          myProgress: 0,
          participantCount: 3,
          leaderboard: const [],
          rewards: const [],
          badges: const [],
          isJoined: false,
          coachName: 'Coach',
          emoji: '👟');
      await _show(t,
          challenges: [ch], notifier: () => ChallengeNotifier([ch], svc));
      expect(find.text('Join'), findsWidgets);
      await t.tap(find.text('Join').last);
      await t.pump(const Duration(milliseconds: 200));
      await t.tap(find.text('Join').last, warnIfMissed: false);
      await t.pump(const Duration(milliseconds: 500));
      expect(svc.joins, 1, reason: 'premise: one join sent (MC-3)');
      expect(find.textContaining("Couldn't join"), findsNothing,
          reason: 'the ignored tap is not a failed join');
      svc.release.complete();
      await _settle(t);
      expect(find.textContaining("Couldn't join"), findsNothing);
      await _unmount(t);
    });
  });
}

class _HeldJoin extends LiveChallengeService {
  final release = Completer<void>();
  int joins = 0;
  @override
  Future<void> joinChallenge(String challengeId) async {
    joins++;
    await release.future;
  }
}
