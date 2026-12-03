import 'dart:convert';

import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/workout_history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Workout History (C-APP-01/02/03).
//
//  01 · The screen says "All completed sessions" but read only the newest 20
//       (`getWorkoutHistory(limit: 20)`) and offered nothing more: a member's
//       21st-oldest workout and everything before it could never be seen.
//  02 · An expanded session listed EVERY row of `workout_set_logs`, including
//       `completed = false` ones — a set that was only edited (its weight
//       pre-filled with the prescribed load) and never done. Records, volume,
//       progression and the finish dialog count confirmed sets only (104).
//  03 · Sets were grouped by `exercise_name`, so a workout that prescribes a
//       movement twice showed one heading with "1 2 3 1 2 3" under it.

/// What every REST read answers.
var _answer = '[]';

class _Client extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode(_answer)), 200,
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

/// 45 completed sessions on the server, newest first; answers what was asked.
class _History extends WorkoutService {
  final asked = <int>[];
  List<Map<String, dynamic>> setLogs = const [];

  @override
  Future<List<Map<String, dynamic>>> getWorkoutHistory({int limit = 20}) async {
    asked.add(limit);
    return [
      for (var i = 0; i < 45 && i < limit; i++)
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
  Future<List<Map<String, dynamic>>> getSessionSetLogs(String sessionId) async =>
      setLogs;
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

  testWidgets('C-APP-01 · sessions older than the first page can be reached',
      (tester) async {
    final svc = _History();
    await show(tester, svc);
    expect(find.text('Session 0'), findsOneWidget,
        reason: 'guard the premise: the newest session is listed');

    final more = find.text('Show older sessions');
    await tester.scrollUntilVisible(more, 400,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(more);
    await settle(tester);
    expect(svc.asked.last, greaterThan(20),
        reason: 'THE defect: only the newest 20 were ever asked for');

    await tester.scrollUntilVisible(find.text('Session 30'), 400,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Session 30'), findsOneWidget);

    // All 45 shown: nothing more to offer.
    await tester.scrollUntilVisible(find.text('Show older sessions'), 400,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Show older sessions'));
    await settle(tester);
    await tester.scrollUntilVisible(find.text('Session 44'), 400,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Show older sessions'), findsNothing);
    await close(tester);
  });

  testWidgets('C-APP-02/03 · a session lists confirmed sets, one heading per instance',
      (tester) async {
    final svc = _History()
      ..setLogs = [
        // Instance A: two squats confirmed, a third only edited.
        {'exercise_name': 'Back Squat', 'exercise_instance_id': 'A', 'set_number': 1,
         'reps': 5, 'weight_kg': 100, 'completed': true, 'logged_at': '2026-11-28T12:00:00Z'},
        {'exercise_name': 'Back Squat', 'exercise_instance_id': 'A', 'set_number': 2,
         'reps': 5, 'weight_kg': 100, 'completed': true, 'logged_at': '2026-11-28T12:03:00Z'},
        // Instance B: the same movement again, later in the workout.
        {'exercise_name': 'Back Squat', 'exercise_instance_id': 'B', 'set_number': 1,
         'reps': 8, 'weight_kg': 70, 'completed': true, 'logged_at': '2026-11-28T12:30:00Z'},
      ];
    await show(tester, svc);
    await tester.tap(find.text('Session 0'));
    await settle(tester);
    expect(find.text('Back Squat'), findsNWidgets(2),
        reason: 'two instances of one movement are two sections');
    await close(tester);
  });

  test('C-APP-02 · an edited-but-unconfirmed set is not listed as done', () async {
    _answer = jsonEncode([
      {'exercise_name': 'Deadlift', 'set_number': 1, 'reps': 5, 'weight_kg': 140, 'completed': true},
      {'exercise_name': 'Deadlift', 'set_number': 2, 'reps': 5, 'weight_kg': 140, 'completed': false},
      // A row from before migration 104 carries no flag: it was done.
      {'exercise_name': 'Deadlift', 'set_number': 3, 'reps': 5, 'weight_kg': 140},
    ]);
    addTearDown(() => _answer = '[]');
    final shown = await WorkoutService().getSessionSetLogs('s1');
    expect(shown.map((r) => r['set_number']), [1, 3],
        reason: 'THE defect: set 2 was typed into, never done, and listed');
  });
}
