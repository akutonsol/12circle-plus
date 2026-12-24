import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_owner_server.dart';

// Mission 19 · core sweep AJ-5 · AI Coach's Back was a bare
// `Navigator.pop`.
//
// The AI-Guided paths open /ai-coach with `context.go` (the Train hub's
// modality banner, Home's start card for an AI-Guided member), which
// replaces the location: the shell's navigator holds that one page. Back
// popped it — "You have popped the last page off of the stack" in a debug
// build, an empty page in release. Back now pops when there is a page under
// it (Home's AI card pushes) and otherwise goes Home, the codebase's
// `canPop() ? pop() : go(somewhere)` idiom (core/widgets/back_leading.dart,
// P5-APP-05).
//
// MOCKED: as m18_ai_coach_refresh_once_test (MemberOwnerServer, one member
// signed in), inside a GoRouter shell like the app's.
// HOW TO SEE IT FAIL: ai_coach_screen.dart from
// cplus-run/mission19/before_copies/aj5/.

late MemberOwnerServer _server;

Future<void> _settle(WidgetTester t, [int n = 10]) async {
  for (var i = 0; i < n; i++) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<GoRouter> _pump(WidgetTester t, String start) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(900, 3000);
  addTearDown(t.view.reset);
  final router = GoRouter(initialLocation: start, routes: [
    ShellRoute(
      builder: (_, __, child) => Scaffold(body: child),
      routes: [
        GoRoute(path: '/home', builder: (_, __) => const Text('AT /home')),
        GoRoute(path: '/train', builder: (_, __) => const Text('AT /train')),
        GoRoute(path: '/ai-coach', builder: (_, __) => const AICoachScreen()),
      ],
    ),
  ]);
  addTearDown(router.dispose);
  await t.pumpWidget(
      ProviderScope(child: MaterialApp.router(routerConfig: router)));
  await _settle(t);
  return router;
}

Future<void> _back(WidgetTester t) async {
  await t.tap(find.byTooltip('Back'));
  // Route transitions on the test clock only (a transition ticked across
  // runAsync reads time going backwards).
  await t.pump();
  await t.pump(const Duration(milliseconds: 600));
}

Future<void> _close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 6));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _server = MemberOwnerServer();
    await initTwoMemberSupabase(_server);
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  testWidgets('opened with go (the Train hub banner): Back goes Home',
      (t) async {
    await t.runAsync(() => signInAs(memberA));
    expect(Supabase.instance.client.auth.currentUser?.id, memberA);
    final router = await _pump(t, '/train');
    router.go('/ai-coach');
    await _settle(t);
    expect(find.text('AI Coach'), findsOneWidget, reason: 'premise');
    await _back(t);
    expect(t.takeException(), isNull,
        reason: 'THE defect: the last page was popped off the stack');
    expect(find.text('AT /home'), findsOneWidget);
    await _close(t);
  });

  testWidgets('opened with push (Home\'s AI card): Back pops to Home',
      (t) async {
    await t.runAsync(() => signInAs(memberA));
    final router = await _pump(t, '/home');
    router.push('/ai-coach');
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await _settle(t);
    expect(find.text('AI Coach'), findsOneWidget, reason: 'premise');
    await _back(t);
    expect(t.takeException(), isNull);
    expect(find.text('AT /home'), findsOneWidget);
    expect(find.text('AI Coach'), findsNothing);
    await _close(t);
  });
}
