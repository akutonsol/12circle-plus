import 'dart:convert';

import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/workout_history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// J8 · Workout History, two failures (P5 app-journey audit, P3).
//
//  * "Show older sessions" that failed replaced the WHOLE list with "Could not
//    load history": the sessions already on screen went with it.
//  * Expanding a session whose sets failed to load showed a dead "Failed to
//    load sets"; the failure stayed cached, so re-opening the session showed it
//    again and the sets could not be reached until the app restarted.

class _Client extends http.BaseClient {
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

/// 45 sessions on the server, newest first. Reads fail on request.
class _History extends WorkoutService {
  bool failOlder = false;
  bool failFirst = false;
  bool failSets = false;
  /// Any read from now on fails (a refresh, e.g. after a finished workout).
  bool failAll = false;
  int count = 45;
  final asked = <int>[];
  var setReads = 0;

  @override
  Future<List<Map<String, dynamic>>> getWorkoutHistory({int limit = 20}) async {
    asked.add(limit);
    if (failFirst || failAll || (failOlder && limit > workoutHistoryPageSize)) {
      throw StateError('history read failed');
    }
    return [
      for (var i = 0; i < count && i < limit; i++)
        {
          'id': 's$i',
          'workout_title': 'Session $i',
          'completed_at': '2026-11-${(28 - (i % 27)).toString().padLeft(2, '0')}T12:00:00+00:00',
          'duration_seconds': 1800,
          'calories_burned': 200,
        },
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionSetLogs(String sessionId) async {
    setReads++;
    if (failSets) throw StateError('set read failed');
    return [
      {'exercise_name': 'Back Squat', 'exercise_instance_id': 'A', 'set_number': 1,
       'reps': 5, 'weight_kg': 100, 'completed': true, 'logged_at': '2026-11-28T12:00:00Z'},
    ];
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Client(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, _History svc) async {
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [workoutServiceProvider.overrideWithValue(svc)],
      child: const MaterialApp(home: WorkoutHistoryScreen()),
    ));
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  Finder scrollable() => find.byType(Scrollable).first;

  testWidgets('a failed "Show older sessions" keeps the sessions already shown, '
      'says so, and Try again reads the older page', (tester) async {
    final svc = _History()..failOlder = true;
    await show(tester, svc);
    expect(find.text('Session 0'), findsOneWidget, reason: 'premise');

    await tester.scrollUntilVisible(find.text('Show older sessions'), 400,
        scrollable: scrollable());
    await tester.tap(find.text('Show older sessions'));
    await settle(tester);

    expect(find.text('Could not load history'), findsNothing,
        reason: 'THE defect: the loaded list was replaced by an error');
    await tester.scrollUntilVisible(find.text('Session 0'), -400,
        scrollable: scrollable());
    expect(find.text('Session 0'), findsOneWidget);
    await tester.scrollUntilVisible(find.text("Couldn't load sessions"), 400,
        scrollable: scrollable());
    expect(find.text("Couldn't load sessions"), findsOneWidget);

    svc.failOlder = false;
    await tester.tap(find.text('Try again'));
    await settle(tester);
    expect(svc.asked.last, greaterThan(workoutHistoryPageSize),
        reason: 'the retry asks for the older page again');
    await tester.scrollUntilVisible(find.text('Session 30'), 400,
        scrollable: scrollable());
    expect(find.text('Session 30'), findsOneWidget);
    expect(find.text("Couldn't load sessions"), findsNothing);
    await close(tester);
  });

  testWidgets('control: a first read that fails, with nothing to keep, still '
      'says so in place of the list', (tester) async {
    final svc = _History()..failFirst = true;
    await show(tester, svc);
    expect(find.text('Could not load history'), findsOneWidget);
    expect(find.text('Session 0'), findsNothing);
    await close(tester);
  });

  // Review of the fix above: `skipError` keeps the previous list for ANY failed
  // reload, not only a further page. A refresh (finishing a workout invalidates
  // the history) that fails must not pass for "no workouts", nor be called a
  // failure of "older" sessions.
  void refresh(WidgetTester tester) => ProviderScope.containerOf(
          tester.element(find.byType(WorkoutHistoryScreen)))
      .invalidate(workoutHistoryProvider);

  testWidgets('a failed refresh of an empty history says so, not "no workouts"',
      (tester) async {
    final svc = _History()..count = 0;
    await show(tester, svc);
    expect(find.text('Could not load history'), findsNothing, reason: 'premise: empty');
    svc.failAll = true;
    refresh(tester);
    await settle(tester);
    expect(find.text('Could not load history'), findsOneWidget,
        reason: 'a failed read is never shown as the empty state');
    expect(find.text('Try again'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a failed refresh of a shown list keeps it and does not call it '
      '"older"', (tester) async {
    final svc = _History();
    await show(tester, svc);
    svc.failAll = true;
    refresh(tester);
    await settle(tester);
    expect(find.text('Session 0'), findsOneWidget);
    await tester.scrollUntilVisible(find.text("Couldn't load sessions"), 400,
        scrollable: scrollable());
    expect(find.text("Couldn't load sessions"), findsOneWidget);
    expect(find.textContaining('older sessions'), findsNothing);
    await close(tester);
  });

  testWidgets("a session's sets that failed to load can be tried again",
      (tester) async {
    final svc = _History()..failSets = true;
    await show(tester, svc);
    await tester.tap(find.text('Session 0'));
    await settle(tester);
    expect(find.text('Back Squat'), findsNothing, reason: 'premise: the read failed');
    expect(find.text('Try again'), findsOneWidget,
        reason: 'THE defect: "Failed to load sets" offered no way to try again');
    expect(find.text("Couldn't load this session's sets"), findsOneWidget);

    svc.failSets = false;
    await tester.tap(find.text('Try again'));
    await settle(tester);
    expect(find.text('Back Squat'), findsOneWidget);
    expect(svc.setReads, 2);
    await close(tester);
  });
}
