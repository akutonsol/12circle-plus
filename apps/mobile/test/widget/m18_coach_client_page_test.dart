// Mission 18 · three decision-free defects on the coach's page for a client
// (coach workflows sweep, CW-1..CW-3). Each group says what was wrong.
//
// CW-1 · "Set Nutrition Targets" showed a number pad for "Notes (optional)".
// Every field went through one `_field` helper that set
// `keyboardType: TextInputType.number`, so on a phone the coach could not
// type "Eat whole foods" into the notes (the hint itself is words). The
// targets stay on the number pad; the notes get a text keyboard, and what is
// typed there is what is sent.
//
// CW-2 · the timeline's "Account Created" and "Onboarding Completed" printed
// the first ten characters of the stored instant, which is the UTC date: a
// client who signed up at 21:00 in New York was listed under the next day.
// The weight, photo and workout events already go through `localDayOf`.
//
// CW-3 · the age was `difference(dob).inDays / 365`, so it went up a few days
// before each birthday (one day per leap year lived). Every server
// computation of the same age (`age(date_of_birth)`) uses the calendar.
//
// Harness: m15_coach_nutrition_plan_input_test.dart's, copied (the REAL
// CoachProgramService against a fake PostgREST); only `_pumpPage` takes the
// client's detail row.
//
// HOW TO SEE IT FAIL: run against cb3b883's client_detail_screen.dart: the
// notes field is TextInputType.number; in a zone behind UTC (the host's
// America/Jamaica, or TZ=America/New_York) the timeline shows the next day;
// `calendarAge` does not exist (the page shows 40 for a 39-year-old).
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:io' as io;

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
        _Mode.http500 => _json(request, 500, {
            'code': 'XX000',
            'message': 'boom',
            'details': null,
            'hint': null
          }),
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
  await t
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await _settle(t);
}

Future<void> _pumpPage(WidgetTester t,
    [Map<String, Object?> detail = const {}]) async {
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
            ...detail,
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

Finder _field(String hint) => find
    .byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == hint);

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

  const notesHint = 'Eat whole foods, avoid processed...';

  testWidgets('the notes field opens a text keyboard, not the number pad',
      (t) async {
    await _pumpPage(t);
    await _open(t, 'Set Nutrition Targets');

    final notes = t.widget<TextField>(_field(notesHint));
    expect(notes.keyboardType, isNot(TextInputType.number),
        reason: 'THE defect: a number pad for free-text notes');
    expect(notes.keyboardType, TextInputType.text);
  });

  testWidgets('the five targets keep the number pad', (t) async {
    await _pumpPage(t);
    await _open(t, 'Set Nutrition Targets');

    for (final hint in ['1850', '140', '170', '60', '64']) {
      expect(
          t.widget<TextField>(_field(hint)).keyboardType, TextInputType.number,
          reason: 'target "$hint" is a number');
    }
  });

  testWidgets('words typed in the notes are what is sent', (t) async {
    await _pumpPage(t);
    await _open(t, 'Set Nutrition Targets');
    await t.enterText(_field('1850'), '2200');
    await t.enterText(_field('140'), '150');
    await t.enterText(_field('170'), '240');
    await t.enterText(_field('60'), '70');
    await t.enterText(_field(notesHint), 'Eat whole foods, 3 meals a day');
    await _tapText(t, 'Save Nutrition Plan');

    expect(server.writes.first, 'POST assign_nutrition_plan');
    final sent =
        jsonDecode(server.writes[1].substring(5)) as Map<String, dynamic>;
    expect(sent['p_notes'], 'Eat whole foods, 3 meals a day');
  });

  group('CW-2 · the timeline dates sign-up on the coach\'s own day', () {
    String ymd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
        '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

    testWidgets('an evening sign-up is listed under its own day, not UTC\'s',
        (t) async {
      final evening = DateTime(2026, 6, 1, 21, 30);
      await _pumpPage(t, {
        'created_at': evening.toUtc().toIso8601String(),
        'onboarding_complete': true,
      });

      expect(find.text('Account Created'), findsOneWidget);
      expect(find.text('Onboarding Completed'), findsOneWidget);
      expect(find.text(ymd(evening)), findsNWidgets(2),
          reason: 'THE defect: both events showed the UTC date');
      final utcDay = ymd(evening.toUtc());
      if (utcDay != ymd(evening)) {
        expect(find.text(utcDay), findsNothing);
      }
    });

    test('premise: in this zone the case above can fail on the old code', () {
      final evening = DateTime(2026, 6, 1, 21, 30);
      if (ymd(evening.toUtc()) == ymd(evening)) {
        markTestSkipped('this zone (${evening.timeZoneName}) is not behind '
            'UTC at 21:30, so the UTC and local days agree: the dated case '
            'passes on the old code too. Run with TZ=America/New_York.');
      }
    });

    // M18 · FT-3: the dated case discriminates only in a zone behind UTC, so
    // this guard holds the fix in every zone (CI runs in UTC).
    test('source: both sign-up events go through localDayOf, which is local',
        () {
      final src = io.File(
              'lib/features/dashboard/presentation/client_detail_screen.dart')
          .readAsStringSync();
      for (final label in ['Account Created', 'Onboarding Completed']) {
        expect(
            RegExp("'date':\\s*localDayOf\\(createdAt\\),\\s*'label':\\s*'$label'")
                .hasMatch(src),
            isTrue,
            reason: '$label is dated on the viewer\'s day');
        expect(
            RegExp("'date':\\s*createdAt(\\s*\\?\\?\\s*'')?,\\s*'label':\\s*'$label'")
                .hasMatch(src),
            isFalse,
            reason: 'the stored instant\'s UTC date is not used for $label');
      }
      final body = RegExp(r'String localDayOf\(String\? iso\) \{[\s\S]*?\n\}')
          .firstMatch(src)!
          .group(0)!;
      expect(body, contains('.toLocal()'));
    });
  });

  group('CW-3 · the age counts birthdays, not 365-day years', () {
    test('the day before the 40th birthday is still 39', () {
      expect(calendarAge(DateTime(1986, 1, 2), DateTime(2026, 1, 1)), 39,
          reason: 'THE defect: 14,609 days / 365 = 40.02');
      expect(calendarAge(DateTime(1986, 1, 2), DateTime(2026, 1, 2)), 40);
    });

    test('a leap-day birthday turns over on 1 March in a common year', () {
      expect(calendarAge(DateTime(2000, 2, 29), DateTime(2026, 2, 28)), 25);
      expect(calendarAge(DateTime(2000, 2, 29), DateTime(2026, 3, 1)), 26);
      expect(calendarAge(DateTime(2000, 2, 29), DateTime(2028, 2, 29)), 28);
    });

    test('a time of day on either side does not move the age', () {
      expect(calendarAge(DateTime(1990, 7, 15, 23, 59), DateTime(2026, 7, 15)),
          36);
      expect(calendarAge(DateTime(1990, 7, 15), DateTime(2026, 7, 14, 23, 59)),
          35);
    });

    testWidgets('the page shows the calendar age', (t) async {
      final now = DateTime.now();
      // Born tomorrow, 40 years ago: 39 today. The old 365-day division says
      // 40 (forty years hold about ten leap days).
      final dob = DateTime(now.year - 40, now.month, now.day + 1);
      final iso = '${dob.year.toString().padLeft(4, '0')}-'
          '${dob.month.toString().padLeft(2, '0')}-'
          '${dob.day.toString().padLeft(2, '0')}';
      // On 31 December "tomorrow" is next year's 1 January: one year fewer.
      final expected = now.year - dob.year - 1;
      await _pumpPage(t, {'date_of_birth': iso});
      expect(find.text('Age: $expected'), findsOneWidget);
      expect(find.text('Age: ${expected + 1}'), findsNothing);
    });
  });
}
