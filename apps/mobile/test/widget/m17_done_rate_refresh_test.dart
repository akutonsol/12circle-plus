import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_session_manager.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/resume_workout_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · WK-4 · the Train hub's DONE RATE after End and Discard.
//
// DONE RATE is completed / (completed + abandoned) sessions over 30 days
// (WorkoutService.getCompletionRate). Finish re-reads it; End Workout and the
// resume banner's Discard abandon a session — and so change it — but did not,
// and the provider is not autoDispose: the rate stayed as it was until the
// app restarted. Both now re-read it once the server has the abandon; a failed
// abandon (nothing changed) and Leave For Now (nothing abandoned) do not.
//
// Harness for End copied from workout_end_during_finish_test.dart (whose
// header explains it), with a switch to fail the abandon. MOCKED: a fake
// backend over http, overridden providers.
// HOW TO SEE IT FAIL: active_workout_screen.dart and resume_workout_banner.dart
// from cplus-run/mission17/before_copies/wk4/ (failfirst/m17_wk4_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017f4';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// gotrue reads `sub` and `exp` from the body without a round-trip while the
/// token is unexpired, and never verifies the signature on the client.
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

/// The database, as far as finishing a workout can see it.
/// Answers like the backend, and holds the session-complete request open until
/// the test releases it — the save in flight while the client leaves.
class _Backend extends http.BaseClient {
  Completer<void>? hold;
  bool failComplete = false;
  bool failAbandon = false;
  int abandons = 0;

  http.StreamedResponse _reply(
          http.BaseRequest request, int status, Object body) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        request: request,
        headers: {'content-type': 'application/json'},
      );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final body = request is http.Request ? request.body : '';
    if (path.endsWith('/workout_logs') && request.method == 'POST') {
      return _reply(request, 201, []);
    }
    if (path.endsWith('/workout_sessions')) {
      if (request.method == 'POST') {
        return _reply(request, 201, {
          'id': 'session-1',
          'user_id': _uid,
          'workout_id': 'w1',
          'workout_title': 'Workout',
          'workout_snapshot': <String, dynamic>{},
          'status': 'in_progress',
          'elapsed_seconds': 0,
          'started_at': '2026-11-06T10:00:00Z',
        });
      }
      if (request.method == 'PATCH' && body.contains('"abandoned"')) {
        abandons++;
        if (failAbandon) {
          return _reply(request, 500, {'message': 'unavailable'});
        }
      }
      if (request.method == 'PATCH' &&
          (body.contains('"completed"') || body.contains('"abandoned"')) &&
          hold != null) {
        await hold!.future;
      }
      if (request.method == 'PATCH' &&
          body.contains('"completed"') &&
          failComplete) {
        return _reply(request, 500, {'message': 'unavailable'});
      }
    }
    // A write that asks for its row back is answered with it, as PostgREST does:
    // an update that matched nothing is a failure (P0-FL-59b).
    if (request.method == 'PATCH' &&
        request.url.queryParameters.containsKey('select')) {
      return _reply(request, 200, [
        {'id': 'session-1'}
      ]);
    }
    return _reply(request, 200, []);
  }
}

late _Backend _backend;

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

class _Manager extends Fake implements WorkoutSessionManager {
  _Manager({required this.fails});
  final bool fails;
  @override
  Future<void> abandonSession(String sessionId) async {
    if (fails) throw Exception('offline');
  }
}

void main() {
  setUpAll(() async {
    _backend = _Backend();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _backend,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    _backend.hold = null;
    _backend.failComplete = false;
    _backend.failAbandon = false;
    _backend.abandons = 0;
  });

  group('End Workout', () {
    var reads = 0;

    Future<void> open(WidgetTester t) async {
      reads = 0;
      final container = ProviderContainer(overrides: [
        selectedWorkoutProvider
            .overrideWith((ref) => WorkoutService().getSampleWorkouts().first),
        currentStreakProvider.overrideWith((ref) async => 0),
        weeklyWorkoutCountProvider.overrideWith((ref) async => 0),
        totalWorkoutCountProvider.overrideWith((ref) async => 0),
        completionRateProvider.overrideWith((ref) async {
          reads++;
          return 0.5;
        }),
      ]);
      addTearDown(container.dispose);
      // The Train hub, elsewhere in the app, holding the rate.
      final hub = container.listen(completionRateProvider, (_, __) {});
      addTearDown(hub.close);
      await t.binding.setSurfaceSize(const Size(700, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final router = GoRouter(
        initialLocation: '/active-workout',
        routes: [
          ShellRoute(
            builder: (_, __, child) => Scaffold(body: child),
            routes: [
              GoRoute(
                  path: '/home', builder: (_, __) => const Text('home screen')),
              GoRoute(
                  path: '/active-workout',
                  builder: (_, __) => const ActiveWorkoutScreen()),
            ],
          ),
        ],
      );
      addTearDown(router.dispose);
      await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ));
      await _settle(t);
      await t.tap(find.textContaining('Warmed Up'));
      await _settle(t);
      expect(reads, 1, reason: 'premise: the hub read the rate once');
    }

    Future<void> choose(WidgetTester t, String button) async {
      await t.tap(find.bySemanticsLabel('End session'), warnIfMissed: false);
      await _settle(t);
      expect(find.text('Leave this workout?'), findsOneWidget,
          reason: 'premise');
      await t.tap(find.text(button));
      await _settle(t);
    }

    testWidgets('an ended workout re-reads DONE RATE', (t) async {
      await open(t);
      await choose(t, 'End Workout');
      expect(_backend.abandons, 1,
          reason: 'premise: the session was abandoned');
      expect(find.text('home screen'), findsOneWidget,
          reason: 'premise: it ended');
      expect(reads, 2,
          reason: 'THE defect: the rate kept counting the '
              'session as not abandoned until the app restarted');
    });

    testWidgets('control: a failed End changes nothing and re-reads nothing',
        (t) async {
      await open(t);
      _backend.failAbandon = true;
      await choose(t, 'End Workout');
      expect(_backend.abandons, 1, reason: 'premise: the abandon was tried');
      expect(find.text('home screen'), findsNothing,
          reason: 'premise: still here');
      expect(reads, 1);
    });

    testWidgets('control: Leave For Now abandons nothing and re-reads nothing',
        (t) async {
      await open(t);
      await choose(t, 'Leave For Now');
      expect(_backend.abandons, 0);
      expect(reads, 1);
    });
  });

  group('resume banner Discard', () {
    final session = WorkoutSessionRecord(
        id: 's-1',
        userId: _uid,
        workoutId: 'w-1',
        workoutTitle: 'Lower Body',
        status: 'in_progress',
        startedAt: DateTime.now().subtract(const Duration(minutes: 12)));

    Future<int Function()> discard(WidgetTester t,
        {required bool fails}) async {
      var reads = 0;
      final container = ProviderContainer(overrides: [
        restoringUserIdProvider.overrideWithValue(_uid),
        activeSessionProvider.overrideWith((ref) async => session),
        workoutSessionManagerProvider.overrideWithValue(_Manager(fails: fails)),
        completionRateProvider.overrideWith((ref) async {
          reads++;
          return 0.5;
        }),
      ]);
      addTearDown(container.dispose);
      final hub = container.listen(completionRateProvider, (_, __) {});
      addTearDown(hub.close);
      await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: ResumeWorkoutBanner())),
      ));
      await t.pumpAndSettle();
      expect(find.text('Resume Workout?'), findsOneWidget, reason: 'premise');
      expect(reads, 1, reason: 'premise');
      await t.tap(find.byIcon(Icons.close_rounded));
      await t.pumpAndSettle();
      return () => reads;
    }

    testWidgets('a discarded workout re-reads DONE RATE', (t) async {
      final reads = await discard(t, fails: false);
      expect(find.text('Resume Workout?'), findsNothing, reason: 'premise');
      expect(reads(), 2, reason: 'THE defect: the rate was not re-read');
    });

    testWidgets('control: a failed discard re-reads nothing', (t) async {
      final reads = await discard(t, fails: true);
      expect(find.text('Resume Workout?'), findsOneWidget, reason: 'premise');
      expect(reads(), 1);
    });
  });
}
