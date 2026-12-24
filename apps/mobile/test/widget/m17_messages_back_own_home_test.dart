import 'dart:async';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/messaging_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// Mission 17 · RM-3 · Messages' Back sent a coach to the CLIENT home.
//
// Messages is opened with `go` (12 call sites, the coach dashboard's header
// among them), which leaves nothing to pop; Back was `context.go('/home')`
// for every role, and the router does not move a signed-in coach off /home,
// so a coach left the coach app for the client Home screen. Back now does
// what Notifications' Back does (notifications_back_goes_to_own_home_test):
// pop, or go to the home the router lands that role on; an unconfirmed role
// keeps /home.
//
// Harness as notifications_back_goes_to_own_home_test.dart. MOCKED.
// HOW TO SEE IT FAIL: messaging_screen.dart from
// cplus-run/mission17/before_copies/rm3/ (failfirst/m17_rm3_prefix.log).

void main() {
  final server = OwnedRowsPostgrest();
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  Future<void> backFromMessages(WidgetTester tester, String? role,
      {bool pushed = false,
      String profileOf = memberA,
      Future<Map<String, dynamic>?> Function()? profile,
      Future<Map<String, dynamic>?> Function()? reread}) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 1800);
    addTearDown(tester.view.reset);
    var reads = 0;
    c = ProviderContainer(overrides: [
      currentUserProfileProvider.overrideWith((ref) {
        // M18 · T-4: with [reread], the first read answers as usual and every
        // later one (after the invalidate below) is [reread].
        if (reread != null && reads++ > 0) return reread();
        return profile?.call() ?? Future.value({'id': profileOf, 'role': role});
      }),
    ]);
    await tester.runAsync(() async {
      // Mission 18 · CM-F3: a [profile] given by the test may still be
      // loading, or fail: Back is pressed without waiting for it.
      if (profile == null) await c.read(currentUserProfileProvider.future);
      if (reread != null) {
        // A re-read: Riverpod keeps the previous value through it.
        c.invalidate(currentUserProfileProvider);
        c.read(currentUserProfileProvider);
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      await settled(server);
    });
    final router = GoRouter(
        initialLocation: pushed ? '/coach-dashboard' : '/messages',
        routes: [
          GoRoute(
              path: '/messages', builder: (_, __) => const MessagingScreen()),
          GoRoute(
              path: '/home',
              builder: (_, __) => const Scaffold(body: Text('CLIENT HOME'))),
          GoRoute(
              path: '/coach-dashboard',
              builder: (_, __) => const Scaffold(body: Text('COACH HOME'))),
          GoRoute(
              path: '/admin-dashboard',
              builder: (_, __) => const Scaffold(body: Text('ADMIN HOME'))),
        ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    if (pushed) {
      router.push('/messages');
    }
    await settledFrames(tester, server, step: const Duration(milliseconds: 50));
    expect(find.text('Messages'), findsOneWidget,
        reason: 'premise: on Messages');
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

  testWidgets("a coach's Back goes to the coach dashboard, not the client home",
      (tester) async {
    await backFromMessages(tester, 'coach');
    expect(find.text('CLIENT HOME'), findsNothing,
        reason: 'THE defect: a coach was sent to the client home');
    expect(find.text('COACH HOME'), findsOneWidget);
    await done(tester);
  });

  testWidgets("an admin's Back goes to the admin dashboard", (tester) async {
    await backFromMessages(tester, 'admin');
    expect(find.text('CLIENT HOME'), findsNothing, reason: 'THE defect');
    expect(find.text('ADMIN HOME'), findsOneWidget);
    await done(tester);
  });

  testWidgets("control: a client's Back still goes to the client home",
      (tester) async {
    await backFromMessages(tester, 'client');
    expect(find.text('CLIENT HOME'), findsOneWidget);
    await done(tester);
  });

  // (Review of RM-3, F3: this was named "an unconfirmed role"; a profile
  // read with no role is a confirmed answer. The unconfirmed case follows.)
  testWidgets('control: a profile with no role keeps /home', (tester) async {
    await backFromMessages(tester, null);
    expect(find.text('CLIENT HOME'), findsOneWidget);
    await done(tester);
  });

  testWidgets(
      "control: an unconfirmed role — another member's profile, saying "
      'coach — keeps /home', (tester) async {
    await backFromMessages(tester, 'coach', profileOf: memberB);
    expect(find.text('COACH HOME'), findsNothing,
        reason: "a role read for someone else is not this member's");
    expect(find.text('CLIENT HOME'), findsOneWidget);
    await done(tester);
  });

  // Mission 18 · CM-F3 (the reviewer named three unconfirmed cases: another
  // account's profile, above; a profile still loading; a failed read). Back
  // must still answer, and never with a role it has not confirmed.
  testWidgets('control: the profile still loading keeps /home', (tester) async {
    final never = Completer<Map<String, dynamic>?>();
    await backFromMessages(tester, null, profile: () => never.future);
    expect(c.read(currentUserProfileProvider).isLoading, isTrue,
        reason: 'premise: still loading when Back was pressed');
    expect(find.text('CLIENT HOME'), findsOneWidget,
        reason: 'Back answered without waiting for the profile');
    expect(find.text('COACH HOME'), findsNothing);
    await done(tester);
  });

  testWidgets('control: a failed profile read keeps /home', (tester) async {
    await backFromMessages(tester, null,
        profile: () => Future.error(StateError('profile read failed')));
    expect(c.read(currentUserProfileProvider).hasError, isTrue,
        reason: 'premise: the read failed');
    expect(find.text('CLIENT HOME'), findsOneWidget);
    expect(find.text('COACH HOME'), findsNothing);
    await done(tester);
  });

  // M18 · T-4 (test review): the two cases above hold no role at all, so they
  // cannot tell a confirmed role from an unconfirmed one. The realistic hazard
  // is ANOTHER member's coach profile held as the previous value through a
  // re-read still in flight, or one that failed (Riverpod's AsyncLoading /
  // AsyncError with a previous value).
  for (final failed in [false, true]) {
    testWidgets(
        "control: another member's coach profile held through a "
        '${failed ? 'failed' : 'pending'} re-read keeps /home', (tester) async {
      final never = Completer<Map<String, dynamic>?>();
      await backFromMessages(tester, 'coach',
          profileOf: memberB,
          reread: () => failed
              ? Future.error(StateError('profile re-read failed'))
              : never.future);
      final held = c.read(currentUserProfileProvider);
      expect((held.isLoading, held.hasError), (!failed, failed),
          reason: 'premise: the re-read is ${failed ? 'failed' : 'pending'}');
      expect(held.value, {'id': memberB, 'role': 'coach'},
          reason: "premise: B's coach profile is held as the previous value");
      expect(find.text('CLIENT HOME'), findsOneWidget,
          reason: "a coach role held for someone else is not this member's");
      expect(find.text('COACH HOME'), findsNothing);
      await done(tester);
    });
  }

  // Review of RM-3, F2: pushed by a coach, the page under Messages was also
  // the coach's home, so the test passed without the pop. A client pushed
  // over another page proves it: without the pop the client goes /home.
  testWidgets('Messages pushed over a page: Back returns to that page',
      (tester) async {
    await backFromMessages(tester, 'client', pushed: true);
    expect(find.text('COACH HOME'), findsOneWidget,
        reason: 'Back popped to the page Messages was pushed over');
    expect(find.text('CLIENT HOME'), findsNothing,
        reason: "not the client's own home: that would be the fallback");
    await done(tester);
  });
}
