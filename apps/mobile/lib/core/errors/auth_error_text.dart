// The text a user should see when an auth call fails.
//
// ── WHY THIS EXISTS ─────────────────────────────────────────────────────────
// Every auth screen passed the caught object itself into a SnackBar, so a user
// who mistyped a password was shown a Dart object dump:
//
//     AuthApiException(message: Invalid login credentials, statusCode: 400,
//     code: invalid_credentials)
//
// That is `AuthException.toString()` verbatim (gotrue-2.21.0,
// lib/src/types/auth_exception.dart). Confirmed at runtime on Android —
// emulator-5554, API 35 — see docs/MOBILE_QA_SWEEP_2026-09-22.md §23.
//
// ── NO COPY IS INVENTED HERE ────────────────────────────────────────────────
// `AuthException` already carries a `message` field, which gotrue documents as
// *"Human readable error message associated with the error."* The defect was
// never a missing string; it was stringifying the wrapper instead of reading
// the field the provider supplies. So this returns `message` and nothing else,
// and the wording of every auth error stays exactly what the auth provider
// chose.
//
// The single string this file introduces is the fallback below, which applies
// only to errors that are not `AuthException` and therefore carry no
// human-readable message at all. Showing those raw is the same defect.
//
// Diagnostics are not lost: call sites pass the original object to
// `reportError` (lib/core/observability/app_failure.dart), which is where the
// status code and error code belong — an operator's console, not a SnackBar.

import 'package:supabase_flutter/supabase_flutter.dart';

/// User-facing text for an auth failure. Never returns an object dump.
String authErrorText(Object? error) {
  // DD-DEV-01 (qa35, 2026-12-02): AuthRetryableFetchException IS an
  // AuthException, but gotrue fills its `message` with the http client's error
  // string (no response) or the raw response body (5xx) -- not human-readable.
  // A sign-in with no network showed "ClientException with SocketException:
  // Connection refused ... uri=http://<host>/auth/v1/token?grant_type=password".
  // No new copy: the app's existing connection sentence, or the fallback below.
  if (error is AuthRetryableFetchException) {
    return error.statusCode == null
        ? 'Check your connection and try again.'
        : _fallback;
  }
  if (error is AuthException) return error.message;
  return _fallback;
}

const _fallback = 'Something went wrong. Please try again.';
