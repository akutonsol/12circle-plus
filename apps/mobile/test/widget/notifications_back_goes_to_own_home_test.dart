// Notifications' Back sent a coach to the CLIENT home (buildout, P3).
//
// Notifications is opened with `go` from the shared scaffold's bell, which
// leaves nothing to pop; Back then went to `/home` for every role, so a coach
// left the coach app for the client Home screen. It now goes to the home the
// router lands that role on; an unconfirmed role keeps `/home`.
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:circle_fitness/features/notifications/presentation/notifications_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

void main() {
  final server = OwnedRowsPostgrest();
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.rows['notifications'] = [];
    await signInAs(memberA);
  });

  Future<void> backFromNotifications(WidgetTester tester, String? role) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 1800);
    addTearDown(tester.view.reset);
    c = ProviderContainer(overrides: [
      currentUserProfileProvider
          .overrideWith((ref) async => {'id': memberA, 'role': role}),
    ]);
    await tester.runAsync(() async {
      c.listen(notificationsProvider, (_, __) {});
      await c.read(currentUserProfileProvider.future);
      await settled(server);
    });
    final router = GoRouter(initialLocation: '/notifications', routes: [
      GoRoute(path: '/notifications', builder: (_, __) => const NotificationsScreen()),
      GoRoute(path: '/home', builder: (_, __) => const Scaffold(body: Text('CLIENT HOME'))),
      GoRoute(path: '/coach-dashboard', builder: (_, __) => const Scaffold(body: Text('COACH HOME'))),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settledFrames(tester, server, step: const Duration(milliseconds: 50));
    await tester.tap(find.bySemanticsLabel('Back'));
    await tester.pumpAndSettle();
  }

  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
    await tester.runAsync(() async {
      c.dispose();
      await settled(server);
    });
    await tester.pump(const Duration(minutes: 2));
  }

  testWidgets("a coach's Back with nothing to pop goes to the coach dashboard",
      (tester) async {
    await backFromNotifications(tester, 'coach');
    expect(find.text('CLIENT HOME'), findsNothing,
        reason: 'THE defect: a coach was sent to the client home');
    expect(find.text('COACH HOME'), findsOneWidget);
    await done(tester);
  });

  testWidgets("control: a client's Back still goes to the client home", (tester) async {
    await backFromNotifications(tester, 'client');
    expect(find.text('CLIENT HOME'), findsOneWidget);
    await done(tester);
  });

  test('each role goes to the home the router lands it on', () {
    expect(notificationsBackFallback('coach'), '/coach-dashboard');
    expect(notificationsBackFallback('admin'), '/admin-dashboard');
    expect(notificationsBackFallback('vendor'), '/vendor-portal');
    expect(notificationsBackFallback('client'), '/home');
    expect(notificationsBackFallback(null), '/home');
  });
}
