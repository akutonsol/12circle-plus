import 'package:circle_fitness/core/widgets/app_top_nav.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/directory_screen.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-7 · four controls a screen reader could not name.
//
// The member's avatar in the Home top bar, the coach's avatar and Coach Tools
// button on the dashboard, and the avatar on Directory were each a bare
// GestureDetector around an image or an icon: TalkBack / VoiceOver announced
// nothing (or "image"), and the 36–40 dp ones were under the 44 dp floor.
// Each is now a NamedIconButton: a button, named, that a screen reader can
// press, with a 44 dp target around the unchanged disc (the controls: a
// plain tap still goes where it went).
//
// Names are the app's own words: 'Profile' as the shell's top bar
// (app_scaffold.dart) names its avatar; 'Open your profile' as Directory's
// sibling, Activity, names its; 'Coach Tools' is the title of the sheet the
// button opens.
//
// MOCKED: fake PostgREST, overridden providers.
// HOW TO SEE IT FAIL: app_top_nav.dart, coach_dashboard_screen.dart and
// directory_screen.dart from cplus-run/mission17/before_copies/ux7/
// (failfirst/m17_ux7_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017e1';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> pumpFor(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Presses [label] as a screen reader does: its node's tap action.
  Future<void> pressAsScreenReader(WidgetTester t, String label) async {
    final node = t.getSemantics(find.bySemanticsLabel(label));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await pumpFor(t);
  }

  GoRouter routerFor(String location, Widget screen) {
    final router = GoRouter(initialLocation: location, routes: [
      GoRoute(path: location, builder: (_, __) => screen),
      GoRoute(path: '/profile', builder: (_, __) => const Text('PROFILE')),
    ]);
    addTearDown(router.dispose);
    return router;
  }

  group('Home top bar', () {
    Future<void> show(WidgetTester t) async {
      fitWindow(t, 390, 844, 1.0);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          confirmedCurrentProfileProvider.overrideWithValue(
              const {'first_name': 'Sam', 'last_name': 'Rivera'}),
          unreadCountProvider.overrideWith((ref) async => 0),
        ],
        child: MaterialApp.router(
            routerConfig: routerFor('/home',
                const Scaffold(body: SafeArea(child: AppTopNavRow())))),
      ));
      await pumpFor(t);
    }

    testWidgets('the avatar is a named button a screen reader can press',
        (t) async {
      final h = t.ensureSemantics();
      await show(t);
      expectNamedButton(t, 'Profile'); // THE defect: no name
      await pressAsScreenReader(t, 'Profile');
      expect(find.text('PROFILE'), findsOneWidget);
      h.dispose();
    });

    testWidgets('control: a tap on the avatar still opens the profile',
        (t) async {
      await show(t);
      await t.tap(find.text('SR')); // the initials
      await pumpFor(t);
      expect(find.text('PROFILE'), findsOneWidget);
    });
  });

  group('Coach dashboard', () {
    Future<void> show(WidgetTester t) async {
      fitWindow(t, 390, 844, 1.0);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          coachClientsProvider.overrideWith((ref) async => const []),
          clientCheckinsProvider.overrideWith((ref) async => const []),
          clientWorkoutLogsProvider.overrideWith((ref) async => const []),
          coachNotificationsProvider
              .overrideWith((ref) => Stream.value(const [])),
          currentUserProfileProvider.overrideWith((ref) async => null),
          currentUserDisplayNameProvider.overrideWithValue('Coach'),
          pendingRequestsProvider.overrideWith((ref) async => const []),
          coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
          coachLeaderboardProvider.overrideWith((ref) async => const []),
          coachTriageSignalsProvider.overrideWith((ref) async => const []),
          coachAiSignalsProvider.overrideWith((ref) async => const []),
          sentInvitesProvider.overrideWith((ref) async => const []),
        ],
        child: MaterialApp.router(
            routerConfig:
                routerFor('/coach-dashboard', const CoachDashboardScreen())),
      ));
      await pumpFor(t);
    }

    Future<void> unmount(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await pumpFor(t);
    }

    testWidgets('Coach Tools is a named button a screen reader can press',
        (t) async {
      final h = t.ensureSemantics();
      await show(t);
      expectNamedButton(t, 'Coach Tools'); // THE defect: no name
      expect(find.text('Coach Tools'), findsNothing, reason: 'premise: shut');
      await pressAsScreenReader(t, 'Coach Tools');
      expect(find.text('Coach Tools'), findsOneWidget,
          reason: 'the sheet it names opened');
      h.dispose();
      await unmount(t);
    });

    testWidgets('the avatar is a named button a screen reader can press',
        (t) async {
      final h = t.ensureSemantics();
      await show(t);
      expectNamedButton(t, 'Profile'); // THE defect: no name
      await pressAsScreenReader(t, 'Profile');
      expect(find.text('PROFILE'), findsOneWidget);
      h.dispose();
      await unmount(t);
    });

    testWidgets('control: plain taps still open the sheet and the profile',
        (t) async {
      await show(t);
      await t.tap(find.byIcon(Icons.grid_view_rounded));
      await pumpFor(t);
      expect(find.text('Coach Tools'), findsOneWidget);
      await unmount(t);
      await show(t);
      await t.tap(find.byIcon(Icons.person).first);
      await pumpFor(t);
      expect(find.text('PROFILE'), findsOneWidget);
      await unmount(t);
    });
  });

  group('Directory', () {
    Future<void> show(WidgetTester t, {double width = 390}) async {
      fitWindow(t, width, 6000, 1.0);
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentFirstNameProvider.overrideWithValue('Sam'),
          confirmedCurrentProfileProvider.overrideWithValue(null),
          assignedWorkoutsProvider.overrideWith((ref) async => const []),
          programSessionStatusProvider.overrideWith((ref) async => const {}),
          assignedCoachProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp.router(
            routerConfig: routerFor('/directory', const DirectoryScreen())),
      ));
      await t.pump(const Duration(milliseconds: 50));
      await t.pump(const Duration(milliseconds: 50));
    }

    for (final w in [320.0, 390.0]) {
      testWidgets(
          '${w.toInt()}dp: the avatar is a named 44 dp button a '
          'screen reader can press', (t) async {
        final h = t.ensureSemantics();
        await show(t, width: w);
        expectNamedButton(t, 'Open your profile'); // THE defect: no name, 40px
        await pressAsScreenReader(t, 'Open your profile');
        expect(find.text('PROFILE'), findsOneWidget);
        h.dispose();
        await t.pumpWidget(const SizedBox());
      });
    }

    testWidgets('control: a tap on the avatar still opens the profile',
        (t) async {
      await show(t);
      // The avatar disc: the header's first ClipOval.
      await t.tap(find
          .descendant(
              of: find.byType(BackdropFilter), matching: find.byType(ClipOval))
          .first);
      await pumpFor(t);
      expect(find.text('PROFILE'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  });
}
