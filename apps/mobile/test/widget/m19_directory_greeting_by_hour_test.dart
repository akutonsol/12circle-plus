import 'package:circle_fitness/core/widgets/app_top_nav.dart'
    show greetingClock;
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/directory_screen.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/two_member_postgrest.dart';

// M19 FL-7 · the Directory header greeted "Good Morning" at every hour. M18
// BK-10 moved Activity's copy of the same header to the top bar's
// greetingForNow(); the Directory was left for M19 (LEDGER_M18 M18-BK10).
//
// The hour is set through `greetingClock` (review F-3), the clock
// greetingForNow reads; the function's own hour boundaries are pinned in
// m18_activity_sweep_test.dart.

const _greetings = ['Good morning', 'Good afternoon', 'Good evening'];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(TwoMemberPostgrest());
  });

  Future<void> show(WidgetTester t) async {
    fitWindow(t, 390, 6000, 1);
    final router = GoRouter(initialLocation: '/directory', routes: [
      GoRoute(path: '/directory', builder: (_, __) => const DirectoryScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      currentFirstNameProvider.overrideWithValue('Sam'),
      confirmedCurrentProfileProvider.overrideWithValue(null),
      assignedWorkoutsProvider.overrideWith((ref) async => const []),
      programSessionStatusProvider.overrideWith((ref) async => const {}),
      assignedCoachProvider.overrideWith((ref) async => null),
    ], child: MaterialApp.router(routerConfig: router)));
    await t.pump(const Duration(milliseconds: 50));
    await t.pump(const Duration(milliseconds: 50));
  }

  // Review F-3: the hour is set through greetingClock, so each greeting is
  // checked on every run, whatever the time of day.
  for (final (hour, greeting) in [
    (9, 'Good morning'),
    (14, 'Good afternoon'),
    (20, 'Good evening'),
  ]) {
    testWidgets('at $hour:00 the Directory header says "$greeting"', (t) async {
      greetingClock = () => DateTime(2026, 12, 7, hour);
      addTearDown(() => greetingClock = DateTime.now);
      await show(t);
      expect(find.text('Good Morning'), findsNothing,
          reason: 'THE defect: a literal "Good Morning" at every hour');
      expect(find.text(greeting), findsOneWidget);
      expect(_greetings.where((g) => find.text(g).evaluate().isNotEmpty),
          [greeting]);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('CONTROL: the name is still under the greeting', (t) async {
    await show(t);
    expect(find.text('Sam'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
