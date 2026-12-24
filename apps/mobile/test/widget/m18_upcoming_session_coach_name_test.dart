// Mission 18 · CH-4 (decision-free half): the check-in hub's "Upcoming
// Sessions" said "… with Coach " and no name.
//
// The calls are read with the embed `coach:coach_id(first_name, last_name)`
// on `user_profiles`. Read from the migrations (not checked on QA, which is
// OD-M18-56): a client may not read their coach's `user_profiles` row, and the
// embed then comes back null, so the line was "Coach " followed by nothing.
// `public_profiles` is the projection a client reads a coach's name from (the
// booking screen does, PD-A23(b)); a name it does not give is said as "your
// coach", the app's own words for an unnamed coach (`with your coach`,
// checkin_screen's empty state). The embed's name, when it does come back,
// is used as before.
//
// Harness: upcoming_calls_soonest_first_test.dart's, copied; its server
// answers `public_profiles` per test.
//
// HOW TO SEE IT FAIL: run against before_copies/ch4/checkin_screen.dart:
// "with Coach " is shown and no name is read.
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

const _uid = '00000000-0000-4000-8000-0000000c0a11';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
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

class _Server extends http.BaseClient {
  List<Map<String, Object?>> calls = [];
  List<Map<String, Object?>> profiles = [];
  bool profilesFail = false;
  final asked = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    asked.add(path.split('/').last);
    if (path.endsWith('/coaching_calls')) return _json(calls, 200, request);
    if (path.endsWith('/public_profiles')) {
      if (profilesFail) {
        return _json(
            {'code': 'XX000', 'message': 'boom', 'details': null, 'hint': null},
            500,
            request);
      }
      return _json(profiles, 200, request);
    }
    return _json(single ? null : [], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

/// A call tomorrow at 10:00 local, as the database returns it.
Map<String, Object?> _call({Map<String, Object?>? coach}) {
  final n = DateTime.now();
  return {
    'id': 'c-1',
    'client_id': _uid,
    'coach_id': 'coach-a',
    'availability_slot_id': null,
    'scheduled_at':
        DateTime(n.year, n.month, n.day + 1, 10).toUtc().toIso8601String(),
    'duration_minutes': 30,
    'call_type': 'check_in',
    'status': 'scheduled',
    'coach': coach,
  };
}

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  final reported = <AppFailure>[];
  setUp(() {
    server
      ..calls = []
      ..profiles = []
      ..profilesFail = false
      ..asked.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
        const ProviderScope(child: MaterialApp(home: CheckinScreen())));
    // The screen animates continuously, so it never settles.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets(
      "the coach's row is not readable: the name comes from "
      'public_profiles', (tester) async {
    server
      ..calls = [_call(coach: null)]
      ..profiles = [
        {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'}
      ];
    await open(tester);
    expect(find.text('with Coach '), findsNothing,
        reason: 'THE defect: "Coach " and no name');
    expect(find.text('with Coach Avery Stone'), findsOneWidget);
  });

  testWidgets('no name anywhere: "with your coach", never a bare "Coach "',
      (tester) async {
    server.calls = [_call(coach: null)];
    await open(tester);
    expect(find.text('with Coach '), findsNothing);
    expect(find.text('with your coach'), findsOneWidget);
  });

  testWidgets('the names read fails: the calls are still listed',
      (tester) async {
    server
      ..calls = [_call(coach: null)]
      ..profilesFail = true;
    await open(tester);
    expect(find.text('Weekly Check-In'), findsOneWidget,
        reason: 'a name is not worth the list');
    expect(find.text('with your coach'), findsOneWidget);
    // M18 · FT-8: the failed read is recorded.
    expect(reported.map((f) => f.origin),
        contains('CheckinScreen._loadCalls.coachNames'));
  });

  testWidgets(
      'control: a name the embed gives is used, and nothing more is '
      'read', (tester) async {
    server.calls = [
      _call(coach: {'first_name': 'Avery', 'last_name': 'Stone'})
    ];
    await open(tester);
    expect(find.text('with Coach Avery Stone'), findsOneWidget);
    expect(server.asked, isNot(contains('public_profiles')));
  });
}
