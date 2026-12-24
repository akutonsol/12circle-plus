import 'package:circle_fitness/features/auth/presentation/forgot_password_screen.dart';
import 'package:circle_fitness/features/auth/presentation/login_screen.dart';
import 'package:circle_fitness/features/auth/presentation/reset_password_screen.dart';
import 'package:circle_fitness/features/auth/presentation/signup_screen.dart';
import 'package:circle_fitness/features/auth/presentation/widgets/auth_design.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-33 · sign in, sign up, and password recovery at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/authfit/probe_prefix.log):
//  * AuthButton — the purple button on all four screens — held its label and
//    arrow in a Row that could not shrink, in a box fixed at 52 dp: "Send Reset
//    Link", "Update Password" and "Create Account" ran off
//    it from 1.3x on 320–360 dp and at 2x everywhere; "Sign in" at 3x.
//  * Sign up: "I agree to the " beside its checkbox could not wrap (from 1.3x
//    on 320 dp).
// The button is at least 52 dp and grows when its label wraps (centred, the
// arrow beside it); "I agree to the " wraps beside the box. Nothing is shrunk.
//
// Harness: signed out — Supabase initialised against an unreachable URL with
// no session, as signup_terms_link_test does. MOCKED (no auth server).
// HOW TO SEE IT FAIL: widgets/auth_design.dart and signup_screen.dart from
// cplus-run/mission17/before_copies/ux33/ (failfirst/m17_ux33_prefix.log).

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(
        ProviderScope(child: MaterialApp.router(routerConfig: router)));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and its button's label (it says the screen is shown).
  final screens = <String, (Widget Function(), String)>{
    'Sign in': (() => const LoginScreen(), 'Sign in'),
    'Sign up': (() => const SignupScreen(), 'Create Account'),
    'Forgot password': (() => const ForgotPasswordScreen(), 'Send Reset Link'),
    'Reset password': (() => const ResetPasswordScreen(), 'Update Password'),
  };

  for (final MapEntry(key: name, value: (screen, button)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen());
            expect(
                find.descendant(
                    of: find.byType(AuthButton), matching: find.text(button)),
                findsOneWidget,
                reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-52: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(Router<Object>));
            await close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    for (final MapEntry(key: name, value: (screen, button))
        in screens.entries) {
      testWidgets(
          'control at ${s}x (860 dp): $name\'s button is 52 dp, its label '
          'whole on one line beside the arrow', (t) async {
        fitWindow(t, 860, 844 * 4, s);
        await open(t, screen());
        final box = find.byType(AuthButton);
        expect(t.getSize(box).height, 52);
        final label = find.descendant(of: box, matching: find.text(button));
        expectWholeOnOneLine(t, label);
        final arrow = t.getRect(find.descendant(
            of: box, matching: find.byIcon(Icons.arrow_forward_rounded)));
        final l = t.getRect(label);
        expect(arrow.left, greaterThan(l.right));
        expect(arrow.center.dy, closeTo(l.center.dy, 2));
        await close(t);
      });
    }

    testWidgets(
        'control at ${s}x (860 dp): "I agree to the Terms of Service" '
        'on one line', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const SignupScreen());
      final a = t.getRect(find.text('I agree to the '));
      final b = t.getRect(find.text('Terms of Service'));
      expect(b.center.dy, closeTo(a.center.dy, 2));
      expect(b.left, greaterThanOrEqualTo(a.right - 1));
      await close(t);
    });
  }
}
