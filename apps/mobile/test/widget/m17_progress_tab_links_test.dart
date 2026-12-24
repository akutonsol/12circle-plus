import 'dart:convert';

import 'package:circle_fitness/core/router/app_router.dart';
import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show todayScoreProvider, weekScoresProvider;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · CN-5 · two links to Progress opened the wrong tab.
//
// The check-in hub's "Measurements" and the daily check-in's "Add a progress
// photo" both went to `/progress`, which opens on Weight: a member who asked
// for measurements or a photo got the weight chart and had to find the tab.
// Progress now takes `?tab=measurements|photos` (anything else is Weight, as
// before) and the two links name their tab. The route is read off the real
// router (`routerProvider`), not a copy of it.
//
// MOCKED: a fake PostgREST (no rows), overridden providers.
// HOW TO SEE IT FAIL: the four files in cplus-run/mission17/before_copies/cn5/
// (failfirst/m17_cn5_prefix.log; the unit group and the screen group cannot
// compile on the old code — `tabFor` and `initialTab` did not exist).

const _uid = '00000000-0000-4000-8000-0000000017c5';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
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

/// A signed-in client with no rows anywhere.
class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (request.url.path.endsWith('/user_profiles')) {
      final row = {'id': _uid, 'role': 'client', 'onboarding_complete': true};
      return _json(single ? row : [row], request);
    }
    return _json(single ? null : [], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Server(),
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  /// The screens keep animations running, so they never settle.
  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  group('ProgressScreen.tabFor', () {
    test('measurements → 1, photos → 2', () {
      expect(ProgressScreen.tabFor('measurements'), 1);
      expect(ProgressScreen.tabFor('photos'), 2);
    });
    test('control: none, or anything else, is Weight (0), as before', () {
      expect(ProgressScreen.tabFor(null), 0);
      expect(ProgressScreen.tabFor('weight'), 0);
      expect(ProgressScreen.tabFor('PHOTOS'), 0);
    });
  });

  group('the links name their tab', () {
    /// [start] mounted in a router whose `/progress` prints the URI it was
    /// opened with.
    Future<void> openAt(WidgetTester t, String start) async {
      await t.binding.setSurfaceSize(const Size(700, 2200));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final router = GoRouter(initialLocation: start, routes: [
        ShellRoute(
          builder: (_, __, child) => Scaffold(body: child),
          routes: [
            GoRoute(path: '/home', builder: (_, __) => const Text('HOME PAGE')),
            GoRoute(
                path: '/checkins',
                builder: (_, __) =>
                    const SingleChildScrollView(child: CheckinHubSections())),
            GoRoute(
                path: '/daily-checkin',
                builder: (_, __) => const DailyCheckinScreen()),
            GoRoute(
                path: '/progress',
                builder: (_, s) => Text('PROGRESS ${s.uri}')),
          ],
        ),
      ]);
      addTearDown(router.dispose);
      final container = ProviderContainer(overrides: [
        assignedCoachProvider.overrideWith((ref) async => null),
        checkinHistoryProvider
            .overrideWith((ref) async => const <WeeklyCheckin>[]),
        todayScoreProvider
            .overrideWith((ref) async => const <String, dynamic>{}),
        weekScoresProvider
            .overrideWith((ref) async => const <Map<String, dynamic>>[]),
        myScoreProvider.overrideWith((ref) async => null),
        recentScoreEventsProvider
            .overrideWith((ref) async => const <Map<String, dynamic>>[]),
      ]);
      addTearDown(container.dispose);
      await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ));
      await settle(t);
    }

    testWidgets('the hub\'s "Measurements" opens Progress on Measurements',
        (t) async {
      await openAt(t, '/checkins');
      await t.tap(find.text('Measurements'));
      await settle(t);
      expect(find.text('PROGRESS /progress?tab=measurements'), findsOneWidget,
          reason: 'THE defect: it opened /progress, the Weight tab');
      await close(t);
    });

    testWidgets('"Add a progress photo" opens Progress on Photos', (t) async {
      await openAt(t, '/daily-checkin');
      final link = find.text('Add a progress photo');
      await t.ensureVisible(link);
      await t.tap(link);
      await settle(t);
      expect(find.text('PROGRESS /progress?tab=photos'), findsOneWidget,
          reason: 'THE defect: it opened /progress, the Weight tab');
      await close(t);
    });
  });

  group('Progress opens on the tab asked for', () {
    Future<void> openScreen(WidgetTester t, Widget screen) async {
      await t.binding.setSurfaceSize(const Size(500, 2400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(child: MaterialApp(home: screen)));
      await settle(t);
    }

    testWidgets('initialTab 1: Measurements', (t) async {
      await openScreen(t, const ProgressScreen(initialTab: 1));
      expect(find.text('Body Progress'), findsOneWidget);
      expect(find.text('CURRENT WEIGHT'), findsNothing);
      await close(t);
    });

    testWidgets('initialTab 2: Photos', (t) async {
      await openScreen(t, const ProgressScreen(initialTab: 2));
      expect(find.text('Start Photos'), findsOneWidget);
      expect(find.text('CURRENT WEIGHT'), findsNothing);
      await close(t);
    });

    testWidgets('control: no tab is Weight, as before', (t) async {
      await openScreen(t, const ProgressScreen());
      expect(find.text('CURRENT WEIGHT'), findsOneWidget);
      await close(t);
    });
  });

  // Mission 17 · REV-PN-6 (progress review F6). go_router keys a page by its
  // path, not its query: a link to `/progress?tab=photos` followed while
  // Progress is already open keeps the same screen, which read its tab only
  // when it was first built — so the link landed on whatever tab was showing.
  // No link in the app does this yet (both start outside Progress); a
  // notification or in-screen link would. The screen now follows a change of
  // the tab it is given; a rebuild that gives the same tab leaves the
  // member's own choice alone.
  // HOW TO SEE IT FAIL: progress_screen.dart from
  // cplus-run/mission17/before_copies/revpn6/ (failfirst/m17_revpn6_prefix.log).
  group('a link to another tab while Progress is open', () {
    Future<GoRouter> openRouter(WidgetTester t, String start) async {
      await t.binding.setSurfaceSize(const Size(500, 2400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final router = GoRouter(initialLocation: start, routes: [
        GoRoute(
            path: '/progress',
            builder: (_, s) => ProgressScreen(
                initialTab:
                    ProgressScreen.tabFor(s.uri.queryParameters['tab']))),
      ]);
      addTearDown(router.dispose);
      await t.pumpWidget(
          ProviderScope(child: MaterialApp.router(routerConfig: router)));
      await settle(t);
      return router;
    }

    testWidgets('on Weight, a link to Photos opens Photos', (t) async {
      final router = await openRouter(t, '/progress');
      expect(find.text('CURRENT WEIGHT'), findsOneWidget, reason: 'premise');
      final screen = t.state(find.byType(ProgressScreen));
      router.go('/progress?tab=photos');
      await settle(t);
      expect(t.state(find.byType(ProgressScreen)), same(screen),
          reason: 'premise: the same screen is kept, not built again');
      expect(find.text('Start Photos'), findsOneWidget,
          reason: 'THE defect: the link stayed on Weight');
      expect(find.text('CURRENT WEIGHT'), findsNothing);
      await close(t);
    });

    testWidgets('on Photos, a link to Measurements opens Measurements',
        (t) async {
      final router = await openRouter(t, '/progress?tab=photos');
      expect(find.text('Start Photos'), findsOneWidget, reason: 'premise');
      router.go('/progress?tab=measurements');
      await settle(t);
      expect(find.text('Body Progress'), findsOneWidget,
          reason: 'THE defect: the link stayed on Photos');
      await close(t);
    });

    testWidgets(
        "control: a rebuild that gives the same tab keeps the member's choice",
        (t) async {
      final router = await openRouter(t, '/progress');
      await t.tap(find.text('Measurements'));
      await settle(t);
      expect(find.text('Body Progress'), findsOneWidget,
          reason: 'premise: the member chose Measurements');
      router.refresh();
      await settle(t);
      expect(find.text('Body Progress'), findsOneWidget,
          reason: 'the route still says Weight, as it did: nothing changed');
      await close(t);
    });
  });

  testWidgets('the real router: /progress?tab=photos builds Progress on Photos',
      (t) async {
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final container = ProviderContainer();
    final router = container.read(routerProvider);
    router.go('/progress?tab=photos');
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    await settle(t);
    expect(router.routerDelegate.currentConfiguration.uri.path, '/progress',
        reason: 'premise: a signed-in client stays on /progress');
    expect(t.widget<ProgressScreen>(find.byType(ProgressScreen)).initialTab, 2,
        reason: 'the route passes the tab on');
    expect(find.text('Start Photos'), findsOneWidget);
    // The app's shell keeps long timers: gone with the container, as the
    // messages-back test does it.
    await t.pumpWidget(const SizedBox());
    container.dispose();
    await t.pump(const Duration(minutes: 2));
  });
}
