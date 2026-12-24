import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 18 · completeness sweep, onboarding & auth: what a screen reader is
// told on Sign In and Create Account. Nothing drawn changes.
//
//  * OA-2: the role chips (Client / Coach / Wellness Partner), which decide
//    the account's role, were read as plain words: no button, no selected
//    state (the selection was shown only by a gradient).
//  * OA-5: while a sign-in or sign-up is running the social buttons were
//    announced as active buttons and ran an empty closure. AuthButton fixed
//    the same case (P0-FL-48): now "disabled" while it runs.
//  * OA-1 (the role only): "Forgot password?" was text with a tap, not a
//    button. Its 20 dp height is NOT changed here: QA_EVIDENCE F-7 recorded
//    that link's size as an owner decision (OWNER_DECISIONS_M18, OD-M18-05).
//
// Harness: the real app root, router and screens, signed out, on the fake
// server (support/account_app.dart). MOCKED.
// HOW TO SEE IT FAIL: login_screen.dart, signup_screen.dart and
// widgets/auth_design.dart from cplus-run/mission18/before_copies/oa125/
// (failfirst/m18_oa125_prefix.log).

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
  });

  Future<SemanticsHandle> open(WidgetTester t, String at) async {
    final s = t.ensureSemantics();
    await mountApp(t, as: null);
    t.view
      ..physicalSize = const Size(390, 2400)
      ..devicePixelRatio = 1;
    appRouter(t).go(at);
    await settleApp(t, 20);
    expect(appPath(t), at, reason: 'premise: on $at');
    return s;
  }

  Future<void> close(WidgetTester t, SemanticsHandle s) async {
    s.dispose();
    await unmountApp(t, _server);
  }

  /// The one node named [label] (a String: exactly; a RegExp: matching —
  /// "Continue with Google" is read with its "G" glyph).
  SemanticsNode node(WidgetTester t, Pattern label) {
    final f = find.bySemanticsLabel(label);
    expect(f, findsOneWidget, reason: 'premise: one node named "$label"');
    return t.getSemantics(f);
  }

  testWidgets('OA-2: the role chips are buttons that say which is selected',
      (t) async {
    final s = await open(t, '/signup');
    expect(
        node(t, 'Client'),
        isSemantics(
            label: 'Client',
            isButton: true,
            hasTapAction: true,
            hasSelectedState: true,
            isSelected: true),
        reason: 'THE defect: the chosen role was not said');
    for (final l in ['Coach', 'Wellness Partner']) {
      expect(
          node(t, l),
          isSemantics(
              label: l,
              isButton: true,
              hasTapAction: true,
              hasSelectedState: true,
              isSelected: false),
          reason: 'THE defect: "$l" was not a button with a state');
    }
    await t.tap(find.text('Coach'));
    await t.pump();
    expect(node(t, 'Coach'), isSemantics(isSelected: true),
        reason: 'the selection follows the tap');
    expect(node(t, 'Client'), isSemantics(isSelected: false));
    await close(t, s);
  });

  testWidgets(
      'OA-5: while signing in, the social buttons are announced disabled; '
      'afterwards enabled again', (t) async {
    final s = await open(t, '/login');
    for (final l in [
      RegExp(r'Continue with Apple$'),
      RegExp(r'Continue with Google$')
    ]) {
      expect(node(t, l), isSemantics(isButton: true, hasTapAction: true),
          reason:
              'control: "${l.pattern}" is a button with a tap before a sign-in');
    }
    final hold = _server.holds['POST token'] = Completer<void>();
    await t.enterText(find.byType(TextField).at(0), 'alba@example.com');
    await t.enterText(find.byType(TextField).at(1), 'secret-pass');
    await t.tap(find.text('Sign in'));
    await t.pump(const Duration(milliseconds: 100));
    expect(_server.of('token', method: 'POST'), isNotEmpty,
        reason: 'premise: the sign-in is in flight');
    for (final l in [
      RegExp(r'Continue with Apple$'),
      RegExp(r'Continue with Google$')
    ]) {
      expect(
          node(t, l),
          isSemantics(
              isButton: true,
              hasEnabledState: true,
              isEnabled: false,
              hasTapAction: false),
          reason:
              'THE defect: "${l.pattern}" was announced active and did nothing');
    }
    _server.fails['POST token'] = 400; // refused: the form is back
    hold.complete();
    await settleApp(t, 20);
    for (final l in [
      RegExp(r'Continue with Apple$'),
      RegExp(r'Continue with Google$')
    ]) {
      expect(
          node(t, l),
          isSemantics(
              hasEnabledState: true, isEnabled: true, hasTapAction: true),
          reason: 'enabled again once the sign-in has answered');
    }
    await close(t, s);
  });

  testWidgets(
      'OA-1 (role only): "Forgot password?" is a button, and opens '
      'the reset flow', (t) async {
    final s = await open(t, '/login');
    expect(
        node(t, 'Forgot password?'),
        isSemantics(
            label: 'Forgot password?', isButton: true, hasTapAction: true),
        reason: 'THE defect: read as plain text');
    await t.tap(find.text('Forgot password?'));
    await settleApp(t, 20);
    expect(appPath(t), '/forgot-password');
    await close(t, s);
  });
}
