// Mission 15, nutrition: the coach's "Set Nutrition Targets" sheet.
//
// _save read each field with int.tryParse and, when any of calories, protein,
// carbs or fat was blank or not a whole number ("150g", "240.5", "2,200"),
// returned with nothing said: the button did nothing. Water was read the same
// way and an unreadable value was sent as null, which cleared the client's
// existing water target. Now the first problem is named in the sheet, nothing
// is written, and a fixed field saves exactly what is shown.
//
// Harness: client_detail_prefill_failure_never_wipes_test.dart's, unchanged.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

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

// P0-FL-12 — the coach's client page must never wipe a client's plan or habits
// after a failed read.
//
//  1. Set Nutrition Targets pre-filled the form with a `.then` and no error
//     handler: a failed read left it blank and Save wrote the blanks over the
//     client's plan.
//  2. Assign Habits did the same, and assignHabits switches OFF every active
//     habit before inserting, so Save wiped the client's habits.
//  3. clientHasPaidPlan turned a failed subscriptions read into `false`, and the
//     page said "Coaching services unlock once this client subscribes…".
//
// Review round (UX/security/QA notes): the inputs and habit toggles are locked
// too until the read succeeds (so a successful Try again never merges into
// blind edits); the notices are live regions with a labelled Try again and a
// distinct repeat-failure title; the Action Center tells "still checking"
// from "couldn't check"; the in-flight retry, the loading text, a failed
// refresh after a success, and each network exception class are pinned.
//
// The REAL CoachProgramService runs against a fake PostgREST (500, a thrown
// network exception, or a held response per table); the fake records every
// write.
//
// HOW TO SEE IT FAIL: check out e8ef987's client_detail_screen.dart and
// coach_program_service.dart — the failed-read tests find no failure notice,
// an enabled Save, and a write sent. The review-round tests fail on 90e307a's
// client_detail_screen.dart (copy, locked inputs, live regions, snackbars).

const _uid = '00000000-0000-4000-8000-0000000c0ac1';
const _clientId = '00000000-0000-4000-8000-00000000c1e1';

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

enum _Mode { ok, http500, network, socket, timeout, authRetryable }

/// Reads of the tables under test fail per [fail] (or wait on [hold]);
/// everything else answers. Every non-GET is recorded in [writes] and fails
/// per [failWrite].
class _Server extends http.BaseClient {
  final Map<String, _Mode> fail = {};
  final Map<String, _Mode> failWrite = {};
  final Map<String, Completer<void>> hold = {};
  Map<String, Object?>? plan;
  List<Map<String, Object?>> habits = [];
  bool subscribed = true;
  final List<String> writes = [];

  void reset() {
    fail.clear();
    failWrite.clear();
    for (final h in hold.values) {
      if (!h.isCompleted) h.complete();
    }
    hold.clear();
    plan = null;
    habits = [];
    subscribed = true;
    writes.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final table = path.split('/').last;
    // P0-FL-37: the page reads the client's assessment through this RPC. It is
    // a POST but a READ (it changes nothing the coach owns), so it is not one
    // of the writes these tests count. No row: "No assessment on file".
    if (table == 'get_client_assessment') return _json(request, 200, []);
    if (request.method != 'GET' && request.method != 'HEAD') {
      writes.add('${request.method} $table');
      final body = request is http.Request ? request.body : '';
      if (table == 'assign_nutrition_plan') writes.add('body $body');
      final failed = _failure(request, failWrite[table] ?? _Mode.ok);
      if (failed != null) return failed;
      return _json(request, request.method == 'POST' ? 201 : 200, []);
    }
    final h = hold[table];
    if (h != null) await h.future;
    final failed = _failure(request, fail[table] ?? _Mode.ok);
    if (failed != null) return failed;
    final wantsObject =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    final List<Object?> rows = switch (table) {
      'client_nutrition_plans' => [if (plan != null) plan],
      'client_habits' => habits,
      'subscriptions' => [
          if (subscribed) {'id': 'sub-1'}
        ],
      _ => [],
    };
    if (wantsObject) {
      // maybeSingle(): an absent row is PostgREST's 406 "0 rows".
      if (rows.isEmpty) {
        return _json(request, 406, {
          'code': 'PGRST116',
          'message': 'JSON object requested, multiple (or no) rows returned',
          'details': 'The result contains 0 rows',
          'hint': null,
        });
      }
      return _json(request, 200, rows.first);
    }
    return _json(request, 200, rows);
  }

  http.StreamedResponse? _failure(http.BaseRequest request, _Mode mode) =>
      switch (mode) {
        _Mode.network =>
          throw http.ClientException('Connection refused', request.url),
        _Mode.socket => throw const SocketException('Network is unreachable'),
        _Mode.timeout => throw TimeoutException('read timed out'),
        _Mode.authRetryable =>
          throw AuthRetryableFetchException(message: 'fetch failed'),
        _Mode.http500 => _json(request, 500,
            {'code': 'XX000', 'message': 'boom', 'details': null, 'hint': null}),
        _Mode.ok => null,
      };

  http.StreamedResponse _json(
          http.BaseRequest request, int status, Object? body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: request, headers: {'content-type': 'application/json'});
}

/// Client detail runs repeating animations, so `pumpAndSettle` would not return.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// Lets real I/O (the fake server) answer, then settles the frames.
Future<void> _io(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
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
        builder: (_, __) =>
            const ClientDetailScreen(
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

Finder _field(String hint) => find.byWidgetPredicate(
    (w) => w is TextField && w.decoration?.hintText == hint);

/// [text] sits inside a `Semantics(liveRegion: true, container: true)`.
bool _inLiveRegion(WidgetTester t, String text) => find
    .ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate((w) =>
            w is Semantics &&
            w.properties.liveRegion == true &&
            w.container))
    .evaluate()
    .isNotEmpty;

void main() {
  final server = _Server();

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

  setUp(server.reset);

  Future<void> fill(WidgetTester t,
      {String cal = '2200', String pro = '150', String carb = '240',
       String fat = '70', String? water}) async {
    await t.enterText(_field('1850'), cal);
    await t.enterText(_field('140'), pro);
    await t.enterText(_field('170'), carb);
    await t.enterText(_field('60'), fat);
    if (water != null) await t.enterText(_field('64'), water);
  }

  Map<String, dynamic> sent() =>
      jsonDecode(server.writes[1].substring(5)) as Map<String, dynamic>;

  for (final (field, hint, typed, what) in [
    ('calories', '1850', '', 'Enter the calories.'),
    ('protein', '140', '150g', 'Check the protein'),
    ('carbs', '170', '240.5', 'Check the carbs'),
    ('fat', '60', '-70', 'Check the fat'),
    ('calories', '1850', '2,200', 'Check the calories'),
  ]) {
    testWidgets('$field "$typed": the sheet says so and writes nothing',
        (t) async {
      await _pumpPage(t);
      await _open(t, 'Set Nutrition Targets');
      await fill(t);
      await t.enterText(_field(hint), typed);
      await _tapText(t, 'Save Nutrition Plan');

      expect(server.writes, isEmpty, reason: 'nothing is saved');
      final shown = find.textContaining(what);
      expect(shown, findsOneWidget,
          reason: 'THE defect: Save did nothing and said nothing');
      final said = t.widget<Text>(shown).data!;
      expect(_inLiveRegion(t, said), isTrue,
          reason: 'a screen reader hears it');
      expect(t.widget<TextField>(_field(hint)).controller!.text, typed,
          reason: 'what was typed stays as typed');
      expect(find.text('Save Nutrition Plan'), findsOneWidget,
          reason: 'the sheet stays open');

      // Fixed, it saves exactly what is shown.
      await t.enterText(_field(hint), '199');
      await _tapText(t, 'Save Nutrition Plan');
      expect(server.writes.first, 'POST assign_nutrition_plan');
      expect(sent()[switch (field) {
        'calories' => 'p_calories_target',
        'protein' => 'p_protein_g',
        'carbs' => 'p_carbs_g',
        _ => 'p_fat_g',
      }], 199);
      expect(find.text('Nutrition plan saved!'), findsOneWidget);
    });
  }

  testWidgets('an unreadable water target is refused, never sent as "none"',
      (t) async {
    server.plan = {
      'calories_target': 1850, 'protein_g': 140, 'carbs_g': 170, 'fat_g': 60,
      'water_target_oz': 64, 'notes': null,
    };
    await _pumpPage(t);
    await _open(t, 'Set Nutrition Targets');
    expect(t.widget<TextField>(_field('64')).controller!.text, '64',
        reason: 'guard the premise: the current water target is shown');
    await t.enterText(_field('64'), '80 oz');
    await _tapText(t, 'Save Nutrition Plan');

    expect(server.writes, isEmpty,
        reason: 'THE defect: sent as null, clearing the client\'s water target');
    expect(find.textContaining('Check the water'), findsOneWidget);
  });

  testWidgets('control: the loaded plan saves as it was, water included',
      (t) async {
    server.plan = {
      'calories_target': 1850, 'protein_g': 140, 'carbs_g': 170, 'fat_g': 60,
      'water_target_oz': 64, 'notes': null,
    };
    await _pumpPage(t);
    await _open(t, 'Set Nutrition Targets');
    await _tapText(t, 'Save Nutrition Plan');

    expect(server.writes.first, 'POST assign_nutrition_plan');
    expect(sent(), allOf(containsPair('p_calories_target', 1850),
        containsPair('p_protein_g', 140), containsPair('p_carbs_g', 170),
        containsPair('p_fat_g', 60), containsPair('p_water_target_oz', 64)));
  });

  testWidgets('control: a blank water target stays optional (sent as none)',
      (t) async {
    await _pumpPage(t);
    await _open(t, 'Set Nutrition Targets');
    await fill(t);
    await _tapText(t, 'Save Nutrition Plan');

    expect(server.writes.first, 'POST assign_nutrition_plan');
    expect(sent()['p_water_target_oz'], isNull);
    expect(find.text('Nutrition plan saved!'), findsOneWidget);
  });
}
