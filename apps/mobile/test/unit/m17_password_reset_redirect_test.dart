import 'package:circle_fitness/features/auth/data/auth_service.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · RM-2 · the web reset link carries the mark main.dart binds a
// recovery by. Unit; the screen side is m17_forgot_password_test.

void main() {
  test('the web reset link returns to the origin, marked ?recovery=1', () {
    final link = passwordResetRedirect('https://app.example.test');
    expect(link, 'https://app.example.test/?recovery=1');
    // main.dart's test of a launch URL, verbatim.
    final launch = Uri.parse('$link&code=abc');
    expect(launch.queryParameters['recovery'] == '1', isTrue,
        reason: 'the mark survives the ?code= the link comes back with');
  });
}
