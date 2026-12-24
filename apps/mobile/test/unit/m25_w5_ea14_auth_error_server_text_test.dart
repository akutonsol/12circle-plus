import 'package:circle_fitness/core/errors/auth_error_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// M25 · EA-I4-14 (REVIEW_I4_ERRORS_A11Y §2 I4-14) · `authErrorText` returned
// any `AuthException.message` verbatim (auth_error_text.dart:45).
//
// What the auth client really throws was checked against gotrue-2.21.0
// (lib/src/fetch.dart `_handleError`), and the failures go through a real
// GoTrueClient here, answered by a fake http client:
// - every response >= 500 becomes AuthRetryableFetchException (fetch.dart:52),
//   which DD-DEV-01 already shows as the fallback. GoTrue's 500 "Database
//   error saving new user" was therefore NOT shown raw with this version: the
//   first test is a control that passes on BASE.
// - a 4xx with an empty or non-JSON body becomes AuthUnknownException, whose
//   message is the library's parser text ("Received an empty response with
//   status code 403", "Failed to decode error response"). THAT was shown.
// - an AuthApiException with a 5xx status is not produced by this version;
//   it is mapped anyway (defensive, as the retryable 5xx already is), in case
//   a future gotrue raises it.
// A 4xx refusal keeps the provider's own message (controls).

const _fallback = 'Something went wrong. Please try again.';

/// A real auth client whose every request is answered by [answer].
GoTrueClient _client(http.Response Function(http.Request) answer) =>
    GoTrueClient(
      url: 'http://127.0.0.1:1/auth/v1',
      autoRefreshToken: false,
      flowType: AuthFlowType.implicit,
      httpClient: MockClient((r) async => answer(r)),
    );

/// The exception a password sign-in throws against [answer].
Future<Object> _signInError(http.Response Function(http.Request) answer) async {
  try {
    await _client(answer)
        .signInWithPassword(email: 'a@example.com', password: 'secret-pw');
  } catch (e) {
    return e;
  }
  fail('premise: the sign-in must fail');
}

void main() {
  test(
      'control (source scenario): a 500 "Database error saving new user" '
      'arrives as AuthRetryableFetchException and shows the fallback',
      () async {
    final e = await _signInError((_) => http.Response(
        '{"code":500,"error_code":"unexpected_failure",'
        '"msg":"Database error saving new user"}',
        500,
        headers: {'content-type': 'application/json'}));
    expect(e, isA<AuthRetryableFetchException>(),
        reason: 'gotrue-2.21.0 fetch.dart:52 turns every 5xx into this');
    expect(authErrorText(e), _fallback);
  });

  test('a 4xx with an empty body: the fallback, not the parser text', () async {
    final e = await _signInError((_) => http.Response('', 403));
    expect(e, isA<AuthUnknownException>(), reason: 'premise');
    expect((e as AuthException).message,
        'Received an empty response with status code 403',
        reason: 'premise: what was shown');
    expect(authErrorText(e), _fallback,
        reason: 'THE defect: the library\'s parser text was shown');
  });

  test('a 4xx with a non-JSON body (a proxy page): the fallback', () async {
    final e = await _signInError((_) => http.Response(
        '<html><body>403 Forbidden</body></html>', 403,
        headers: {'content-type': 'text/html'}));
    expect(e, isA<AuthUnknownException>(), reason: 'premise');
    expect(authErrorText(e), _fallback,
        reason: 'THE defect: "Failed to decode error response" was shown');
  });

  test(
      'an AuthApiException with a 5xx status: the fallback, never the '
      'server text', () {
    final e = AuthApiException('Database error saving new user',
        statusCode: '500', code: 'unexpected_failure');
    expect(authErrorText(e), _fallback);
  });

  test(
      'control: a 4xx refusal through the real client keeps the '
      'provider\'s own message', () async {
    final e = await _signInError((_) => http.Response(
        '{"code":400,"error_code":"invalid_credentials",'
        '"msg":"Invalid login credentials"}',
        400,
        headers: {'content-type': 'application/json'}));
    expect(e, isA<AuthApiException>(), reason: 'premise');
    expect(authErrorText(e), 'Invalid login credentials');
  });

  test(
      'control: other auth messages are unchanged (a 422 API refusal, a '
      'weak password, a missing session)', () {
    expect(
        authErrorText(AuthApiException('User already registered',
            statusCode: '422', code: 'user_already_exists')),
        'User already registered');
    expect(
        authErrorText(AuthWeakPasswordException(
            message: 'Password should be at least 6 characters.',
            statusCode: '422',
            reasons: const ['length'])),
        'Password should be at least 6 characters.');
    expect(
        authErrorText(AuthSessionMissingException()), 'Auth session missing!');
  });
}
