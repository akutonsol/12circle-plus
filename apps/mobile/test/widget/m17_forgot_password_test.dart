import 'package:circle_fitness/core/errors/auth_error_text.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/data/auth_service.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/auth/presentation/forgot_password_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException;

// Mission 17 · RM-2 · Forgot Password sent its own reset request.
//
// `AuthService.resetPassword` marks the web link `?recovery=1`; main.dart binds
// a password recovery only when that mark is there ("set in resetPassword"),
// because under PKCE a reset link and an OAuth return both come back with
// ?code=. The Forgot Password screen — the only screen that asks for a reset —
// called `resetPasswordForEmail` itself, back to the bare origin: the link
// signed the member in without the set-a-new-password form.
//
// Now the screen asks the service, so there is one reset request in the app
// (its web redirect: m17_password_reset_redirect_test). MOCKED: a fake
// AuthService; the web branch itself cannot run under `flutter test`.
//
// HOW TO SEE IT FAIL: forgot_password_screen.dart from
// cplus-run/mission17/before_copies/rm2/ (failfirst/m17_rm2_prefix.log).

class _FakeAuth extends Fake implements AuthService {
  final resets = <String>[];
  Object? fail;

  @override
  Future<void> resetPassword(String email) async {
    resets.add(email);
    if (fail != null) throw fail!;
  }
}

void main() {
  late List<AppFailure> reported;
  setUp(() {
    reported = [];
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<_FakeAuth> open(WidgetTester t) async {
    final auth = _FakeAuth();
    t.view.physicalSize = const Size(800, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [authServiceProvider.overrideWithValue(auth)],
      child: const MaterialApp(home: ForgotPasswordScreen()),
    ));
    await t.pumpAndSettle();
    return auth;
  }

  Future<void> send(WidgetTester t, String email) async {
    await t.enterText(find.byType(TextField), email);
    await t.tap(find.text('Send Reset Link'));
    await t.pumpAndSettle();
  }

  testWidgets('the reset is asked of AuthService (the one that marks the link)',
      (t) async {
    final auth = await open(t);
    await send(t, '  member@example.com ');
    expect(auth.resets, ['member@example.com'],
        reason: 'THE defect: the screen sent its own, unmarked request');
    expect(find.text('Check your email'), findsOneWidget);
    expect(reported, isEmpty);
  });

  testWidgets('a refused reset is said and reported, and the form stays',
      (t) async {
    final auth = await open(t);
    final refusal = AuthException(
        'For security purposes, you can only '
        'request this after 30 seconds.',
        statusCode: '429');
    auth.fail = refusal;
    await send(t, 'member@example.com');
    expect(auth.resets, hasLength(1),
        reason: 'THE defect: the screen did not ask AuthService');
    expect(find.text(authErrorText(refusal)), findsOneWidget);
    expect(find.text('Send Reset Link'), findsOneWidget);
    expect(reported.map((f) => f.origin), ['ForgotPasswordScreen._submit']);
  });

  testWidgets('control: no email, no request', (t) async {
    final auth = await open(t);
    await send(t, '   ');
    expect(auth.resets, isEmpty);
    expect(find.text('Please enter your email address'), findsOneWidget);
  });
}
