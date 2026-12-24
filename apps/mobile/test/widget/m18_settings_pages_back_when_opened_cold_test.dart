import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/integrations_screen.dart';
import 'package:circle_fitness/features/profile/presentation/notification_preferences_screen.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:circle_fitness/features/settings/presentation/help_center_screen.dart';
import 'package:circle_fitness/features/settings/presentation/privacy_policy_screen.dart';
import 'package:circle_fitness/features/settings/presentation/terms_of_service_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// M18 · SA-1 (sweep SETTINGS_ACCOUNT_NOTIFICATIONS). Six settings pages sit
// in the ShellRoute and closed with a bare `Navigator.of(context).pop()`.
// Opened cold (a web reload keeps the URL, or a bookmark), the page is the
// only one in the shell's navigator: Back — and Personal Info's successful
// Save — popped it and left an empty app with no way out. The house idiom
// (P5-APP-05, back_leading.dart) is `canPop() ? pop() : go(fallback)`.
//
// HOW TO SEE IT FAIL: restore the six screens from
// cplus-run/mission18/before_copies/sa1/.

const _uid = '00000000-0000-4000-8000-0000000f4545';

final _row = {
  'id': _uid,
  'role': 'client',
  'first_name': 'Jordan',
  'last_name': 'Lee',
  'email': 'jordan@example.com',
  'gender': 'Female',
  'height_cm': 172,
  'weight_kg': 82.5,
  'weight_goal_kg': 78.0,
  'training_days_per_week': 4,
  'unit_preference': 'metric',
  'onboarding_complete': true,
};

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> openCold(WidgetTester t, String path, Widget screen) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 3000);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: path, routes: [
      ShellRoute(
        builder: (_, __, child) => Scaffold(body: child),
        routes: [
          GoRoute(
              path: '/settings',
              builder: (_, __) => const Text('AT /settings')),
          GoRoute(path: path, builder: (_, __) => screen),
        ],
      ),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => _row),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('AT /settings'), findsNothing, reason: 'premise');
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  final pages = <String, Widget Function()>{
    '/notification-preferences': () => const NotificationPreferencesScreen(),
    '/integrations': () => const IntegrationsScreen(),
    '/help-center': () => const HelpCenterScreen(),
    '/privacy-policy': () => const PrivacyPolicyScreen(),
    '/terms-of-service': () => const TermsOfServiceScreen(),
    '/personal-info': () => const PersonalInfoScreen(),
  };

  for (final MapEntry(key: path, value: screen) in pages.entries) {
    testWidgets('$path opened cold: Back goes to Settings, not a blank app',
        (t) async {
      await openCold(t, path, screen());
      await t.tap(find.byTooltip('Back').first);
      await settle(t);
      expect(t.takeException(), isNull,
          reason: 'THE defect: "You have popped the last page off"');
      expect(find.text('AT /settings'), findsOneWidget,
          reason: 'THE defect: Back popped the only page');
      await close(t);
    });
  }

  testWidgets('/personal-info opened cold: a successful Save goes to Settings',
      (t) async {
    await openCold(t, '/personal-info', const PersonalInfoScreen());
    await t.enterText(find.byType(TextField).first, 'Jordana');
    await t.pump();
    await t.tap(find.text('Save').first);
    await settle(t);
    expect(server.writes, hasLength(1), reason: 'premise: saved');
    expect(t.takeException(), isNull,
        reason: 'THE defect: "You have popped the last page off"');
    expect(find.text('AT /settings'), findsOneWidget,
        reason: 'THE defect: the save popped the only page');
    await close(t);
  });

  // Review S12-5: opened over Profile, not Settings, so a pop and the
  // `go('/settings')` fallback land on different pages.
  testWidgets('control: opened over Profile, Back returns to it by a pop',
      (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 3000);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/profile', routes: [
      ShellRoute(
        builder: (_, __, child) => Scaffold(body: child),
        routes: [
          GoRoute(
              path: '/profile', builder: (_, __) => const Text('AT /profile')),
          GoRoute(
              path: '/settings',
              builder: (_, __) => const Text('AT /settings')),
          GoRoute(
              path: '/help-center',
              builder: (_, __) => const HelpCenterScreen()),
        ],
      ),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(
        ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await settle(t);
    router.push('/help-center');
    await settle(t);
    expect(find.text('AT /profile'), findsNothing, reason: 'premise');
    await t.tap(find.byTooltip('Back').first);
    await settle(t);
    expect(find.text('AT /profile'), findsOneWidget,
        reason: 'popped back to where it was opened from');
    expect(find.text('AT /settings'), findsNothing,
        reason: 'not sent to the cold fallback');
    expect(router.routerDelegate.currentConfiguration.matches.length, 1,
        reason: 'popped, not a second page on top');
    await close(t);
  });
}
