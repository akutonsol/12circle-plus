import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_save.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// J8 · End-during-Finish (P5 app-journey audit, P2/P3).
//
// 1. "End session" stayed live while Finish was saving: End Workout could
//    abandon the very session the save was completing.
// 2. Finish stops the workout clock before it saves; a failed save left it
//    stopped, so the retry filed a duration that ignored the time since.
//
// Harness copied from workout_finish_after_leaving_test.dart, whose header
// follows.
//
// Finishing a workout saves it over several network round-trips, then resets
// the screen's sets, clears the selected workout ("Clearing the selection is
// what makes completion final") and re-reads every figure the workout changed.
// Its own comments say the screen can be left while the save is in flight —
// /active-workout sits inside the shell, so any tab does it.
//
// Every one of those steps ran through `ref` AFTER the awaits. Riverpod 2.6
// throws `StateError('Cannot use "ref" after the widget was disposed.')`
// (`flutter_riverpod-2.6.1/lib/src/consumer.dart:550`), so once the screen was
// gone the first `ref.read` threw and nothing after it happened:
//
//   * the finished workout stayed selected — re-entering the Zone then started
//     a fresh session for it, the resurrection `_leaveFinishedWorkout` exists
//     to prevent;
//   * no figure was re-read: streak, this week, score and the program stayed
//     as they were before the workout until the app restarted.
//
// The work now goes through the app's ProviderContainer, captured before the
// first await; it outlives the screen.

const _uid = '00000000-0000-4000-8000-0000000f1ea5';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// gotrue reads `sub` and `exp` from the body without a round-trip while the
/// token is unexpired, and never verifies the signature on the client.
String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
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
  int abandons = 0;

  http.StreamedResponse _reply(http.BaseRequest request, int status, Object body) =>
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
      if (request.method == 'PATCH' && body.contains('"abandoned"')) abandons++;
      if (request.method == 'PATCH' &&
          (body.contains('"completed"') || body.contains('"abandoned"')) &&
          hold != null) {
        await hold!.future;
      }
      if (request.method == 'PATCH' && body.contains('"completed"') && failComplete) {
        return _reply(request, 500, {'message': 'unavailable'});
      }
    }
    // A write that asks for its row back is answered with it, as PostgREST does:
    // an update that matched nothing is a failure (P0-FL-59b).
    if (request.method == 'PATCH' && request.url.queryParameters.containsKey('select')) {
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
    _backend.abandons = 0;
  });

  Future<void> open(WidgetTester t) async {
    final container = ProviderContainer(overrides: [
      selectedWorkoutProvider
          .overrideWith((ref) => WorkoutService().getSampleWorkouts().first),
      currentStreakProvider.overrideWith((ref) async => 0),
      weeklyWorkoutCountProvider.overrideWith((ref) async => 0),
      totalWorkoutCountProvider.overrideWith((ref) async => 0),
    ]);
    addTearDown(container.dispose);
    await t.binding.setSurfaceSize(const Size(700, 1400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router = GoRouter(
      initialLocation: '/active-workout',
      routes: [
        ShellRoute(
          builder: (_, __, child) => Scaffold(body: child),
          routes: [
            GoRoute(path: '/home', builder: (_, __) => const Text('home screen')),
            GoRoute(path: '/active-workout', builder: (_, __) => const ActiveWorkoutScreen()),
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
  }

  /// The Zone's clock, as shown (MM:SS).
  String clock(WidgetTester t) => t
      .widgetList<Text>(find.byType(Text))
      .map((w) => w.data ?? '')
      .firstWhere((s) => RegExp(r'^\d\d:\d\d$').hasMatch(s));

  int seconds(String mmss) =>
      int.parse(mmss.substring(0, 2)) * 60 + int.parse(mmss.substring(3));

  testWidgets('End session cannot be used while Finish is saving', (t) async {
    await open(t);
    _backend.hold = Completer<void>();
    await t.tap(find.textContaining('Finish Early'));
    await t.pump(const Duration(milliseconds: 100));

    await t.tap(find.bySemanticsLabel('End session'), warnIfMissed: false);
    await _settle(t);
    expect(find.text('Leave this workout?'), findsNothing,
        reason: 'THE defect: End Workout could abandon the session Finish was completing');

    _backend.hold!.complete();
    await _settle(t);
    expect(_backend.abandons, 0);
    expect(find.byType(WorkoutCompleteDialog), findsOneWidget,
        reason: 'the finish itself went through');
  });

  testWidgets('End session is announced as unavailable while saving, and available again after a failed save', (t) async {
    final handle = t.ensureSemantics();
    await open(t);
    endNode() => t.getSemantics(find.bySemanticsLabel('End session'));
    expect(endNode(), isSemantics(hasEnabledState: true, isEnabled: true), reason: 'premise');

    _backend.failComplete = true;
    _backend.hold = Completer<void>();
    await t.tap(find.textContaining('Finish Early'));
    await t.pump(const Duration(milliseconds: 100));
    expect(endNode(), isSemantics(hasEnabledState: true, isEnabled: false));

    _backend.hold!.complete();
    await _settle(t);
    expect(find.text(workoutSaveFailedMessage), findsOneWidget, reason: 'premise: the save failed');
    expect(endNode(), isSemantics(hasEnabledState: true, isEnabled: true),
        reason: 'after a failure the member may still leave or end the workout');
    handle.dispose();
  });

  testWidgets('a failed Finish keeps the workout clock running', (t) async {
    await open(t);
    _backend.failComplete = true;
    await t.tap(find.textContaining('Finish Early'));
    await _settle(t);
    expect(find.text(workoutSaveFailedMessage), findsOneWidget, reason: 'premise: the save failed');

    final before = seconds(clock(t));
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(seconds(clock(t)), greaterThanOrEqualTo(before + 3),
        reason: 'THE defect: the clock stopped at the failed attempt');
  });

  testWidgets('control: a successful Finish stops the clock and celebrates', (t) async {
    await open(t);
    await t.tap(find.textContaining('Finish Early'));
    await _settle(t);
    expect(find.byType(WorkoutCompleteDialog), findsOneWidget);
    expect(find.text(workoutSaveFailedMessage), findsNothing);
  });
}
