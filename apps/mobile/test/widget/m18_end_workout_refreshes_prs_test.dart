import 'dart:convert';

import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 18 · CL-4 (completeness sweep): End Workout left the Train hub's PRs
// and Strength Progression as they were.
//
// End abandons the session but keeps its set logs ("the work was performed
// and counts toward history and volume", the End dialog's doc), and the PR
// and progression reads count every completed set whatever its session's
// status. Finish re-reads personal records, logged exercise names and
// exercise progression ("Nothing else re-reads these, and none of them
// dispose"); End re-read only DONE RATE (M17 WK-4). A PR set in an ended
// workout stayed off the hub until the app restarted. End now re-reads the
// same three once the server has the abandon; a failed End and Leave For Now
// still re-read nothing.
//
// Harness: the End flow of m17_done_rate_refresh_test.dart on the shared
// signed-in fake (support/row_checking_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: active_workout_screen.dart from
// cplus-run/mission18/before_copies/cl4/ (failfirst/m18_cl4_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000018c4';

class _Backend extends RowCheckingPostgrest {
  _Backend() : super(_uid);

  bool failAbandon = false;
  int abandons = 0;

  http.StreamedResponse _reply(http.BaseRequest r, int status, Object body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final body = request is http.Request ? request.body : '';
    if (path.endsWith('/workout_sessions') && request.method == 'POST') {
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
    if (path.endsWith('/workout_sessions') &&
        request.method == 'PATCH' &&
        body.contains('"abandoned"')) {
      abandons++;
      if (failAbandon) return _reply(request, 500, {'message': 'unavailable'});
    }
    if (request.method == 'PATCH' &&
        request.url.queryParameters.containsKey('select')) {
      return _reply(request, 200, [
        {'id': 'session-1'}
      ]);
    }
    return super.send(request);
  }
}

final _backend = _Backend();

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(_backend);
  });

  setUp(() {
    _backend.failAbandon = false;
    _backend.abandons = 0;
  });

  /// Reads of each hub figure that a set log changes.
  late Map<String, int> reads;

  Future<void> open(WidgetTester t) async {
    reads = {'records': 0, 'names': 0, 'progression': 0};
    final container = ProviderContainer(overrides: [
      selectedWorkoutProvider
          .overrideWith((ref) => WorkoutService().getSampleWorkouts().first),
      currentStreakProvider.overrideWith((ref) async => 0),
      weeklyWorkoutCountProvider.overrideWith((ref) async => 0),
      totalWorkoutCountProvider.overrideWith((ref) async => 0),
      completionRateProvider.overrideWith((ref) async => 0.5),
      personalRecordsProvider.overrideWith((ref) async {
        reads['records'] = reads['records']! + 1;
        return const [];
      }),
      loggedExerciseNamesProvider.overrideWith((ref) async {
        reads['names'] = reads['names']! + 1;
        return const ['Squat'];
      }),
      exerciseProgressionProvider.overrideWith((ref, name) async {
        reads['progression'] = reads['progression']! + 1;
        return const [];
      }),
    ]);
    addTearDown(container.dispose);
    // The Train hub and Strength Progression, elsewhere in the app, holding
    // them.
    for (final p in [
      personalRecordsProvider,
      loggedExerciseNamesProvider,
      exerciseProgressionProvider('Squat'),
    ]) {
      final sub = container.listen(p, (_, __) {});
      addTearDown(sub.close);
    }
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
    expect(reads, {'records': 1, 'names': 1, 'progression': 1},
        reason: 'premise: the hub read each once');
  }

  Future<void> choose(WidgetTester t, String button) async {
    await t.tap(find.bySemanticsLabel('End session'), warnIfMissed: false);
    await _settle(t);
    expect(find.text('Leave this workout?'), findsOneWidget, reason: 'premise');
    await t.tap(find.text(button));
    await _settle(t);
  }

  testWidgets('an ended workout re-reads PRs, exercises and progression',
      (t) async {
    await open(t);
    await choose(t, 'End Workout');
    expect(_backend.abandons, 1, reason: 'premise: the session was abandoned');
    expect(find.text('home screen'), findsOneWidget, reason: 'premise: ended');
    expect(reads, {'records': 2, 'names': 2, 'progression': 2},
        reason: "THE defect: an ended workout's sets count toward PRs and "
            'progression, but the hub kept the old figures until a restart');
  });

  testWidgets('control: a failed End re-reads nothing', (t) async {
    await open(t);
    _backend.failAbandon = true;
    await choose(t, 'End Workout');
    expect(_backend.abandons, 1, reason: 'premise: the abandon was tried');
    expect(find.text('home screen'), findsNothing,
        reason: 'premise: still here');
    expect(reads, {'records': 1, 'names': 1, 'progression': 1});
  });

  testWidgets('control: Leave For Now re-reads nothing', (t) async {
    await open(t);
    await choose(t, 'Leave For Now');
    expect(_backend.abandons, 0);
    expect(reads, {'records': 1, 'names': 1, 'progression': 1});
  });
}
