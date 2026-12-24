import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 18 · OA-3 (completeness sweep): Back on "Change password" left a
// signed-in member's Settings.
//
// Settings opens the reset flow with `push('/forgot-password')` (FIT-030;
// the router keeps that path open for a signed-in member). Its Back was
// `go('/login')` for everyone: for a signed-in member /login is an auth route,
// so the redirect read their role and sent them to their home root (Coach
// Dashboard / Home), or, on a failed role read, to "Couldn't load your
// account". Back now pops when there is a page to pop to — the codebase's
// back idiom (`back_leading.dart`; Messages' Back, M17 RM-3) — and still goes
// to /login when there is none (the signed-out flow, reached by `go`).
//
// Harness: the real app root, router and screens on the fake server
// (support/account_app.dart). MOCKED.
// HOW TO SEE IT FAIL: forgot_password_screen.dart from
// cplus-run/mission18/before_copies/oa3/ (failfirst/m18_oa3_prefix.log).

final _server = AccountServer();
final _realtime = FakeRealtime();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    Map<String, Object?> profile(String id, String first, String role) => {
          'id': id,
          'role': role,
          'onboarding_complete': true,
          'first_name': first,
          'last_name': 'L',
          'coaching_mode': 'coach_guided',
          'created_at': '2026-01-02T10:00:00Z',
        };
    _server.rows['user_profiles:$acctA'] = [profile(acctA, 'Alba', 'client')];
    _server.rows['user_profiles:$acctB'] = [profile(acctB, 'Bruno', 'coach')];
  });

  // review_post PT-1: Settings PUSHES the reset page, so the router's path
  // reads /settings while that page is still on top: the path alone would
  // pass a Back that did nothing. The page must be gone and Settings drawn.
  void onSettings() {
    expect(find.text('Reset password'), findsNothing,
        reason: 'the reset page is closed');
    expect(find.text('Change password'), findsOneWidget,
        reason: "Settings' own row is on screen");
  }

  Future<void> openChangePassword(WidgetTester t, String who) async {
    await mountApp(t, as: who);
    t.view
      ..physicalSize = const Size(390, 2400)
      ..devicePixelRatio = 1;
    appRouter(t).go('/settings');
    await settleApp(t, 20);
    expect(appPath(t), '/settings', reason: 'premise: on Settings');
    await t.tap(find.text('Change password'));
    await settleApp(t, 20);
    expect(find.text('Reset password'), findsOneWidget,
        reason: 'premise: the reset flow is open');
  }

  for (final (who, role) in [(acctA, 'client'), (acctB, 'coach')]) {
    testWidgets(
        "a signed-in $role's Back on Change password returns to "
        'Settings', (t) async {
      await openChangePassword(t, who);
      await t.tap(find.bySemanticsLabel('Back').first);
      await settleApp(t, 20);
      expect(appPath(t), '/settings',
          reason: 'THE defect: Back left Settings for the role home');
      onSettings();
      await unmountApp(t, _server);
    });

    // M18 · review_post PL-3: the footer's "Sign In" was still
    // `go('/login')`.
    testWidgets(
        "a signed-in $role's footer Sign In on Change password returns to "
        'Settings', (t) async {
      await openChangePassword(t, who);
      await t.tap(find.text('Remembered it? Sign In', findRichText: true));
      await settleApp(t, 20);
      expect(appPath(t), '/settings',
          reason: 'it left Settings for the role home');
      onSettings();
      await unmountApp(t, _server);
    });
  }

  testWidgets(
      "the sent page's Back to Sign In returns a signed-in member to "
      'Settings', (t) async {
    await openChangePassword(t, acctA);
    await t.enterText(find.byType(TextField), 'alba@example.com');
    await t.tap(find.text('Send Reset Link'));
    await settleApp(t, 20);
    expect(find.text('Check your email'), findsOneWidget,
        reason: 'premise: the link was sent');
    await t.tap(find.text('Back to Sign In'));
    await settleApp(t, 20);
    expect(appPath(t), '/settings',
        reason: 'THE defect: it left Settings for the role home');
    expect(find.text('Check your email'), findsNothing,
        reason: 'the sent page is closed');
    onSettings();
    await unmountApp(t, _server);
  });

  testWidgets(
      'control: signed out, Forgot password? from Sign In and Back returns '
      'to Sign In', (t) async {
    await mountApp(t, as: null);
    t.view
      ..physicalSize = const Size(390, 2400)
      ..devicePixelRatio = 1;
    appRouter(t).go('/login');
    await settleApp(t, 20);
    expect(appPath(t), '/login', reason: 'premise: on Sign In');
    await t.tap(find.text('Forgot password?'));
    await settleApp(t, 20);
    expect(appPath(t), '/forgot-password', reason: 'premise: reset flow');
    await t.tap(find.bySemanticsLabel('Back').first);
    await settleApp(t, 20);
    expect(appPath(t), '/login');
    await unmountApp(t, _server);
  });
}
