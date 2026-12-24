import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · RM-5 · Assign Habits: a target is saved as typed, or refused
// and said — never replaced by the preset's default.
//
// The coach's targets were read with `int.tryParse`, and null fell back to the
// preset's default (`v ?? default`). client_habits.target_value is numeric, so:
//  * a client's stored 7.5 hours of Sleep was shown as "7.5", and simply
//    re-opening the sheet and tapping Assign saved 8 — every other assigned
//    habit is re-inserted on each Assign;
//  * "7,5" or "7.5" typed was saved as 8; "8,000" steps as 10000; "64oz" as
//    64 by luck of the default; "-20" was saved as -20.
// The field had the plain number keyboard: no decimal key on iOS.
// Now each target is read as measured values are (decimal_input.dart: a point
// or a comma, two decimals, up to six whole digits). One that cannot be read
// is said above the button in those readers' words, and nothing is written —
// the sheet switches every active habit off before it inserts. A BLANK target
// still takes the preset's default, as before.
//
// Harness: client_detail_prefill_failure_never_wipes_test.dart's (the real
// page and sheet over a fake PostgREST), keeping the insert's body. MOCKED.
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission17/before_copies/rm5/.

const _uid = '00000000-0000-4000-8000-0000000c0a75';
const _clientId = '00000000-0000-4000-8000-00000000c175';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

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
  List<Map<String, Object?>> habits = [];
  final List<String> writes = [];

  /// The rows of the last `POST client_habits`.
  List<Map<String, Object?>> inserted = [];

  void reset() {
    habits = [];
    writes.clear();
    inserted = [];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final table = request.url.path.split('/').last;
    if (table == 'get_client_assessment') return _json(request, 200, []);
    if (request.method != 'GET' && request.method != 'HEAD') {
      writes.add('${request.method} $table');
      if (table == 'client_habits' && request.method == 'POST') {
        final body = jsonDecode((request as http.Request).body);
        inserted = [
          for (final r in body is List ? body : [body])
            Map<String, Object?>.from(r as Map)
        ];
      }
      return _json(request, request.method == 'POST' ? 201 : 200, []);
    }
    final List<Object?> rows = switch (table) {
      'client_habits' => habits,
      'subscriptions' => [
          {'id': 'sub-1'}
        ],
      _ => [],
    };
    final wantsObject =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (wantsObject) {
      return rows.isEmpty
          ? _json(request, 406, {
              'code': 'PGRST116',
              'message':
                  'JSON object requested, multiple (or no) rows returned',
              'details': 'The result contains 0 rows',
              'hint': null,
            })
          : _json(request, 200, rows.first);
    }
    return _json(request, 200, rows);
  }

  http.StreamedResponse _json(
          http.BaseRequest request, int status, Object? body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: request, headers: {'content-type': 'application/json'});
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// Lets real I/O (the fake server) answer, then settles the frames.
Future<void> _io(WidgetTester t) async {
  await t
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await _settle(t);
}

Future<void> _pumpPage(WidgetTester t) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1200, 4000);
  addTearDown(t.view.reset);

  final router = GoRouter(
    initialLocation: '/client',
    routes: [
      GoRoute(
        path: '/client',
        builder: (_, __) => const ClientDetailScreen(
            clientId: _clientId, clientName: 'Jordan', owner: _uid),
      ),
    ],
  );
  addTearDown(router.dispose);

  await t.pumpWidget(ProviderScope(
    overrides: [
      // Only the page's unrelated reads are substituted; the service and the
      // paid-plan provider are real.
      clientDetailProvider(_clientId).overrideWith((ref) async => {
            'id': _clientId,
            'first_name': 'Jordan',
            'last_name': 'Test',
            'role': 'client',
          }),
      clientScheduleProvider(_clientId).overrideWith((ref) async => null),
      clientScoreProvider(_clientId).overrideWith((ref) async => null),
    ],
    child: MaterialApp.router(routerConfig: router),
  ));
  await _io(t);
}

/// Opens a sheet and lets its prefill read answer.
Future<void> _open(WidgetTester t, String label) async {
  final target = find.text(label).last;
  await t.ensureVisible(target);
  await _settle(t);
  await t.tap(target);
  await _io(t);
}

Future<void> _tapText(WidgetTester t, String text) async {
  await t.tap(find.text(text).last);
  await _io(t);
}

/// postgrest-dart retries a GET that failed on the connection, with backoff,
/// before it throws: pump (fake time) and yield (real I/O) until [f] appears.
void main() {
  final server = _Server();
  final reported = <String>[];

  setUpAll(() async {
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
  });
  tearDown(resetFailureSink);

  /// [habit]'s name in the sheet.
  Finder inSheet(String habit) =>
      find.descendant(of: find.byType(BottomSheet), matching: find.text(habit));

  /// The target field on the row of [habit] (only a selected habit has one).
  Finder targetOf(String habit) => find.descendant(
      of: find.ancestor(of: inSheet(habit), matching: find.byType(Row)).first,
      matching: find.byType(TextField));

  Map<String, Object?> sent(String habit) =>
      server.inserted.singleWhere((r) => r['name'] == habit);

  Future<void> openSheet(WidgetTester t) async {
    await _pumpPage(t);
    await _open(t, 'Assign Habits');
    expect(find.textContaining("Couldn't load"), findsNothing,
        reason: 'premise: the current habits loaded');
  }

  testWidgets(
      "a client's stored 7.5 h of Sleep is assigned again as 7.5, "
      'not reset to 8', (t) async {
    server.habits = [
      {'name': 'Sleep', 'target_value': 7.5, 'is_active': true},
    ];
    await openSheet(t);
    expect(t.widget<TextField>(targetOf('Sleep')).controller!.text, '7.5',
        reason: 'premise: shown as stored');
    await _tapText(t, 'Assign 1 Habit');
    expect(server.writes,
        containsAllInOrder(['PATCH client_habits', 'POST client_habits']),
        reason: 'premise: assigned');
    expect(sent('Sleep')['target_value'], 7.5,
        reason: 'THE defect: re-assigned at the default, 8');
  });

  for (final (typed, read) in [('7,5', 7.5), ('8.25', 8.25)]) {
    testWidgets('"$typed" hours of Sleep is saved as $read', (t) async {
      await openSheet(t);
      await t.tap(inSheet('Sleep'));
      await _settle(t);
      await t.enterText(targetOf('Sleep'), typed);
      await _tapText(t, 'Assign 1 Habit');
      expect(sent('Sleep')['target_value'], read,
          reason: 'THE defect: saved as the default, 8');
    });
  }

  for (final typed in ['8,000', '10k', '-20', '7.555']) {
    testWidgets(
        'a Steps target of "$typed" is refused and said; no habit is '
        'switched off', (t) async {
      server.habits = [
        {'name': 'Sleep', 'target_value': 7, 'is_active': true},
      ];
      await openSheet(t);
      await t.tap(inSheet('Steps'));
      await _settle(t);
      await t.enterText(targetOf('Steps'), typed);
      await _tapText(t, 'Assign 2 Habits');
      expect(server.writes, isEmpty,
          reason: 'THE defect: "$typed" was saved (as the default 10000, or '
              'as typed), and every habit switched off and re-inserted');
      expect(find.textContaining('Check the Steps target: "$typed"'),
          findsOneWidget);
      expect(find.text('Habits assigned!'), findsNothing);
      expect(reported, isEmpty);
    });
  }

  testWidgets('a target field has a decimal key', (t) async {
    await openSheet(t);
    await t.tap(inSheet('Sleep'));
    await _settle(t);
    expect(t.widget<TextField>(targetOf('Sleep')).keyboardType, decimalKeyboard,
        reason: 'THE defect');
  });

  testWidgets(
      'control: a whole target is saved as typed; a blank one takes '
      'the default, as before', (t) async {
    await openSheet(t);
    await t.tap(inSheet('Steps'));
    await t.tap(inSheet('Water Intake'));
    await _settle(t);
    await t.enterText(targetOf('Steps'), '12000');
    await t.enterText(targetOf('Water Intake'), '');
    await _tapText(t, 'Assign 2 Habits');
    expect(sent('Steps')['target_value'], 12000);
    expect(sent('Water Intake')['target_value'], 64);
    expect(find.text('Habits assigned!'), findsOneWidget);
  });

  // Final review R1-F3: a whole target goes as a whole number, as before
  // (`int.tryParse`). Sent as 12000.0, the numeric column would keep the
  // ".0" and the coach's overview would read "12000.0 steps".
  testWidgets('a whole target is sent as a whole number, not 12000.0',
      (t) async {
    await openSheet(t);
    await t.tap(inSheet('Steps'));
    await t.tap(inSheet('Sleep'));
    await _settle(t);
    await t.enterText(targetOf('Steps'), '12000');
    await t.enterText(targetOf('Sleep'), '8,0');
    await _tapText(t, 'Assign 2 Habits');
    expect(sent('Steps')['target_value'],
        isA<int>().having((v) => v, 'value', 12000));
    expect(
        sent('Sleep')['target_value'], isA<int>().having((v) => v, 'value', 8));
  });
}
