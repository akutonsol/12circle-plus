import 'package:circle_fitness/core/errors/auth_error_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// DD-DEV-01 · found on the qa35 emulator (2026-12-02, Android 15 arm64, a dev
// build pointed at a closed loopback port): signing in with no reachable
// server showed the user the raw client error, including the auth endpoint
// URL. gotrue reports both "no response" and a 5xx as
// AuthRetryableFetchException, whose `message` is not human-readable.

void main() {
  test('no response: the connection sentence, never the client error', () {
    final e = AuthRetryableFetchException(
        message: 'ClientException with SocketException: Connection refused '
            '(OS Error: Connection refused, errno = 111), address = 10.0.2.2, '
            'port = 35052, uri=http://10.0.2.2:59999/auth/v1/token?grant_type=password');
    final text = authErrorText(e);
    expect(text, 'Check your connection and try again.',
        reason: 'THE defect: the raw ClientException text, with the endpoint URL');
    expect(text, isNot(contains('http')));
  });

  test('a 5xx: the generic fallback, never the response body', () {
    final e = AuthRetryableFetchException(
        message: '<html><body>502 Bad Gateway</body></html>', statusCode: '502');
    expect(authErrorText(e), 'Something went wrong. Please try again.');
  });

  test('control: an API refusal still shows the provider\'s own message', () {
    final e = AuthApiException('Invalid login credentials',
        statusCode: '400', code: 'invalid_credentials');
    expect(authErrorText(e), 'Invalid login credentials');
  });
}
