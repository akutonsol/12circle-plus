import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/coach_client_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/strength_progression_screen.dart';

/// P5-APP-05 (journeys 10/11). `/coach-client-workouts` is opened with
/// `context.go` (Needs You Today), and `/strength-progression` cold (web
/// refresh, deep link). Their Back was a bare `context.pop()`, which throws
/// "There is nothing to pop" when nothing is under the page: a dead Back.

Future<void> _pump(WidgetTester t, String start, List<Override> overrides) async {
  final router = GoRouter(
    initialLocation: start,
    routes: [
      ShellRoute(
        builder: (_, __, child) => Scaffold(body: child),
        routes: [
          GoRoute(path: '/coach-dashboard', builder: (_, __) => const Text('AT /coach-dashboard')),
          GoRoute(path: '/train', builder: (_, __) => const Text('AT /train')),
          GoRoute(path: '/coach-client-workouts', builder: (_, __) => const CoachClientWorkoutScreen()),
          GoRoute(path: '/strength-progression', builder: (_, __) => const StrengthProgressionScreen()),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  await t.pumpWidget(ProviderScope(
    overrides: overrides,
    child: MaterialApp.router(routerConfig: router),
  ));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('client workout stats: Back returns to the coach dashboard', (t) async {
    await _pump(t, '/coach-client-workouts', [
      currentUserProvider.overrideWithValue(null),
      restoringUserIdProvider.overrideWithValue('coach-1'),
      clientWorkoutStatsProvider('coach-1').overrideWith((ref) async => const []),
    ]);
    await t.tap(find.bySemanticsLabel('Back'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('AT /coach-dashboard'), findsOneWidget);
  });

  testWidgets('strength progression opened cold: Back returns to Train', (t) async {
    await _pump(t, '/strength-progression', [
      currentUserProvider.overrideWithValue(null),
      loggedExerciseNamesProvider.overrideWith((ref) async => const <String>[]),
    ]);
    await t.tap(find.bySemanticsLabel('Back'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('AT /train'), findsOneWidget);
  });
}
