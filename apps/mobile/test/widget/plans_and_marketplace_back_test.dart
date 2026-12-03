import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// P5-APP-07 (journeys 5/12/13). Two exits that assumed a page underneath:
///
/// * Find a Coach's back arrow was `Navigator.pop(context)`. The Directory's
///   Coaches tile and Messages open it with `context.go`, so the shell held
///   only this page: popping it emptied the shell (go_router asserts in debug,
///   nothing to show in release).
/// * Plans' Close was `maybePop()`. "Back to plans" after a cancelled
///   checkout opens /upgrade with `context.go`: Close did nothing.

Future<void> _pump(WidgetTester t, String start) async {
  await t.binding.setSurfaceSize(const Size(700, 1600));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final router = GoRouter(
    initialLocation: start,
    routes: [
      ShellRoute(
        builder: (_, __, child) => Scaffold(body: child),
        routes: [
          GoRoute(path: '/directory', builder: (_, __) => const Text('AT /directory')),
          GoRoute(path: '/profile', builder: (_, __) => const Text('AT /profile')),
          GoRoute(path: '/coach-marketplace', builder: (_, __) => const CoachMarketplaceScreen()),
          GoRoute(path: '/upgrade', builder: (_, __) => const UpgradeScreen()),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  await t.pumpWidget(ProviderScope(
    overrides: [
      currentUserProvider.overrideWithValue(null),
      coachMarketplaceProvider.overrideWith((ref) async => const []),
      clientPlanProvider.overrideWith((ref) async => ClientPlan.free),
      mySubscriptionsProvider.overrideWith((ref) async => const []),
      myCoachesProvider.overrideWith((ref) async => const []),
      membershipTierProvider.overrideWith((ref) async => null),
      assignedCoachProvider.overrideWith((ref) async => null),
    ],
    child: MaterialApp.router(routerConfig: router),
  ));
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('Find a Coach opened with go: Back returns to the Directory',
      (t) async {
    await _pump(t, '/coach-marketplace');
    await t.tap(find.byTooltip('Back'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('AT /directory'), findsOneWidget);
  });

  testWidgets('Plans opened with go: Close leaves the screen', (t) async {
    await _pump(t, '/upgrade');
    await t.tap(find.bySemanticsLabel('Close'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('AT /profile'), findsOneWidget,
        reason: 'Close did nothing: there was no page to pop');
  });
}
