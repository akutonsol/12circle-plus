import 'dart:convert';

import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_hub.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart';
import 'package:go_router/go_router.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show todayScoreProvider, weekScoresProvider;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// P5-APP-01/02/03 (journey 9). The check-in screen inside the app's real
// navigation shape: a ShellRoute whose nested navigator holds the page, the
// success dialog on the root navigator, the page opened with `go` (the bottom
// nav's Check-In tab).
//
// * "Back to Home" popped the SHELL navigator with the screen's context, not
//   the dialog: the last shell page was popped (go_router asserts) and the
//   dialog stayed up, undismissable.
// * After a saved check-in the form stayed live under the dialog: system Back
//   closed the dialog and Submit wrote the week again.
// * At 320 dp the header and the Energy/Stress pickers overflowed.

const _uid = '00000000-0000-4000-8000-00000000c41d';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// See workout_finish_truth_test.dart: the token is read, never verified.
String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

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

class _Backend extends http.BaseClient {
  bool checkinFails = false;
  int checkinWrites = 0;

  /// This week's row as the server holds it; null is no row.
  String? weekStatus;

  http.StreamedResponse _reply(http.BaseRequest request, int status, Object body) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        request: request,
        headers: {'content-type': 'application/json'},
      );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/weekly_checkins') && request.method == 'POST') {
      if (checkinFails) {
        return _reply(request, 500, {'message': 'simulated failure', 'code': 'XX000'});
      }
      checkinWrites++;
      return _reply(request, 201, []);
    }
    if (request.url.path.endsWith('/weekly_checkins') && weekStatus != null) {
      return _reply(request, 200, [
        {'id': 'this-week', 'status': weekStatus},
      ]);
    }
    return _reply(request, 200, []);
  }
}

late _Backend _backend;

void main() {
  setUpAll(() async {
    _backend = _Backend();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _backend,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    _backend
      ..checkinFails = false
      ..checkinWrites = 0
      ..weekStatus = null;
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, Size size) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router = GoRouter(
      initialLocation: '/daily-checkin',
      routes: [
        ShellRoute(
          builder: (_, __, child) => Scaffold(body: child),
          routes: [
            GoRoute(path: '/home', builder: (_, __) => const Text('HOME PAGE')),
            GoRoute(path: '/checkins', builder: (_, __) => const Text('HUB PAGE')),
            GoRoute(path: '/daily-checkin', builder: (_, __) => const DailyCheckinScreen()),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    final container = ProviderContainer(overrides: [
      assignedCoachProvider.overrideWith((ref) async => null),
      checkinHistoryProvider.overrideWith((ref) async => const <WeeklyCheckin>[]),
      todayScoreProvider.overrideWith((ref) async => const <String, dynamic>{}),
      weekScoresProvider.overrideWith((ref) async => const <Map<String, dynamic>>[]),
      myScoreProvider.overrideWith((ref) async => null),
      recentScoreEventsProvider.overrideWith((ref) async => const <Map<String, dynamic>>[]),
    ]);
    addTearDown(container.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    await settle(t);
  }

  Future<void> tapSubmit(WidgetTester t) async {
    final submit = find.text(checkinSubmitLabel(const AsyncData(null)));
    await t.ensureVisible(submit);
    await t.tap(submit);
    await settle(t);
  }

  testWidgets('"Back to Home" closes the dialog and lands on Home', (t) async {
    await open(t, const Size(700, 2200));
    await tapSubmit(t);
    expect(_backend.checkinWrites, 1);
    expect(find.text('Weekly Check-In Complete!'), findsOneWidget);

    await t.tap(find.descendant(
        of: find.byType(Dialog), matching: find.text('Back to Home')));
    await settle(t);

    expect(t.takeException(), isNull);
    expect(find.text('Weekly Check-In Complete!'), findsNothing,
        reason: 'the dialog must close');
    expect(find.text('HOME PAGE'), findsOneWidget);
  });

  testWidgets('closing the dialog with system Back does not reopen the form',
      (t) async {
    await open(t, const Size(700, 2200));
    await tapSubmit(t);
    expect(find.text('Weekly Check-In Complete!'), findsOneWidget);

    // Android / browser Back: barrierDismissible does not stop it.
    await t.binding.handlePopRoute();
    await settle(t);

    expect(find.text('Weekly Check-In Complete!'), findsNothing);
    expect(find.text(checkinSubmitLabel(const AsyncData(null))), findsNothing,
        reason: 'the week is done; the form must not offer a second write');
    expect(find.text('Already Checked In!'), findsOneWidget);
    expect(_backend.checkinWrites, 1);
  });

  testWidgets('the form fits a 320 dp phone', (t) async {
    await open(t, const Size(320, 2200));
    expect(t.takeException(), isNull, reason: 'header or pickers overflow');
    expect(find.text(checkinSubmitLabel(const AsyncData(null))), findsOneWidget);
  });
}
