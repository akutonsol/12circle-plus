import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/read_all_rows.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/compliance/data/compliance_service.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M22 · C-08 (M21 area C). The coach's "Needs you today" triage and the
// Compliance roster read their clients' histories across ALL clients in one
// request each, newest first, with no paging. PostgREST answers at most
// `max_rows` (1000) rows to a request and says nothing about the rest, so
// once the coach's clients had more than 1000 newer rows between them, the
// QUIETEST clients — exactly the ones "At risk" exists for — fell off the
// end: no last session (read as "has not started", so never "At risk"), no
// unreviewed check-in, no unanswered message, and on the roster no recent
// check-in (no credit) and a wrong action-item rate.
//
// The reads now page (`readAllRows`), or, where only each client's newest
// row is wanted, page newest-first until every client has been seen
// (`readFirstPerKey`). Each page is bounded by max_rows and ordered by a
// unique key last. A failed page fails the read; it is not a short list.
//
// The fake server is the hosted one's shape: at most 1000 rows per request,
// honouring the filters these reads use, order, offset and limit.
//
// HOW TO SEE IT FAIL: restore coach_triage_provider.dart,
// compliance_service.dart and read_all_rows.dart from
// cplus-run/mission22/before_copies/fix3_C08/.

const _maxRows = 1000;
const _coach = '00000000-0000-4000-8000-0000000c0ac4';
const _quiet = '00000000-0000-4000-8000-00000000a000';
String _busy(int i) =>
    '00000000-0000-4000-8000-0000000b${i.toString().padLeft(4, '0')}';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _coach,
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
          'id': _coach,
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

/// An in-memory PostgREST: the filters these reads use, order, offset and
/// limit, and at most [_maxRows] rows per answer.
class _Server extends http.BaseClient {
  final tables = <String, List<Map<String, Object?>>>{};
  final asked = <String, List<Map<String, String>>>{};

  /// (table, offset) pairs answered once with a 500.
  final failOnce = <(String, int)>{};

  /// Runs before a table request is answered (e.g. to sign out mid-read).
  Future<void> Function(String table, int offset)? onRequest;

  void clear() {
    tables.clear();
    asked.clear();
    failOnce.clear();
    onRequest = null;
  }

  static bool _match(Map<String, Object?> row, String col, String cond) {
    final v = row[col];
    String s(Object? o) => '$o';
    if (cond == 'is.null') return v == null;
    if (cond == 'not.is.null') return v != null;
    if (cond.startsWith('eq.')) return s(v) == cond.substring(3);
    if (cond.startsWith('gte.')) {
      return v != null && s(v).compareTo(cond.substring(4)) >= 0;
    }
    if (cond.startsWith('in.(')) {
      final list = cond
          .substring(4, cond.length - 1)
          .split(',')
          .map((e) => e.replaceAll('"', ''))
          .toSet();
      return list.contains(s(v));
    }
    throw UnsupportedError('fake PostgREST: $col=$cond');
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final table = path.split('/').last;
    final q = request.url.queryParameters;
    (asked[table] ??= []).add(q);
    if (path.contains('/rpc/')) return _json([], request);
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final hook = onRequest;
    if (hook != null && !path.contains('/auth/')) await hook(table, offset);
    if (failOnce.remove((table, offset))) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(
              jsonEncode({'message': 'upstream timeout', 'code': '57014'}))),
          500,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    var rows = [...?tables[table]];
    for (final e in q.entries) {
      if (const {'select', 'order', 'offset', 'limit'}.contains(e.key)) {
        continue;
      }
      if (e.key == 'or') {
        final parts = e.value.substring(1, e.value.length - 1).split(',');
        rows = rows
            .where((r) => parts.any((p) {
                  final i = p.indexOf('.');
                  return _match(r, p.substring(0, i), p.substring(i + 1));
                }))
            .toList();
        continue;
      }
      rows = rows.where((r) => _match(r, e.key, e.value)).toList();
    }
    final order = q['order'];
    if (order != null) {
      final keys = order.split(',').map((k) => k.split('.')).toList();
      rows.sort((a, b) {
        for (final k in keys) {
          // M24 · M22-C08-F3: nulls where PostgreSQL puts them, as asked
          // (`nullsfirst` / `nullslast`; unstated, FIRST under DESC and LAST
          // under ASC). A null was compared as the string 'null': first
          // under `desc` even when the read asked for `nullslast`.
          final desc = k.contains('desc');
          final nullsFirst =
              k.contains('nullsfirst') || (desc && !k.contains('nullslast'));
          final va = a[k[0]], vb = b[k[0]];
          if (va == null || vb == null) {
            if (va == null && vb == null) continue;
            return (va == null) == nullsFirst ? -1 : 1;
          }
          final c = '$va'.compareTo('$vb');
          if (c != 0) return desc ? -c : c;
        }
        return 0;
      });
    }
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
    // M24 · M22-C08-F3: only the selected columns come back, as from
    // PostgREST (the M23 fake's projection, m23_coach_paging_hardening_test):
    // a read that leaves out a column it then uses fails here as it would
    // against the server.
    final select = q['select'];
    if (select != null && select != '*') {
      final cols = [for (final c in select.split(',')) c.trim()];
      if (!cols.every(RegExp(r'^\w+$').hasMatch)) {
        throw UnsupportedError('fake PostgREST: select=$select');
      }
      rows = [
        for (final r in rows)
          {
            for (final c in cols)
              if (r.containsKey(c)) c: r[c]
          },
      ];
    }
    return _json(rows, request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

final _now = DateTime.now();

/// [days] calendar days before today, at local noon, as a UTC instant.
String _daysAgo(int days, [int minute = 0]) =>
    DateTime(_now.year, _now.month, _now.day - days, 12, minute)
        .toUtc()
        .toIso8601String();

String _id(String prefix, int n) => '$prefix-${n.toString().padLeft(6, '0')}';

void main() {
  final server = _Server();
  late List<AppFailure> failures;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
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

  // A test below signs the coach out; every test starts signed in as the
  // coach whatever ran before it, so the file passes in any order (M23).
  setUp(() async {
    if (Supabase.instance.client.auth.currentUser?.id != _coach) {
      await Supabase.instance.client.auth
          .recoverSession((await _SeededSession().accessToken())!);
    }
    server.clear();
    failures = [];
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

  /// The coach's active clients: [_quiet] first, then [busy] busy ones.
  void clients(int busy, {bool quietHasProfile = true}) {
    final ids = [_quiet, for (var i = 0; i < busy; i++) _busy(i)];
    server.tables['coach_client_relationships'] = [
      for (final id in ids)
        {'coach_id': _coach, 'client_id': id, 'status': 'active'},
    ];
    server.tables['user_profiles'] = [
      if (quietHasProfile)
        {
          'id': _quiet,
          'first_name': 'Quinn',
          'last_name': 'Quiet',
          'avatar_url': null
        },
      for (var i = 0; i < busy; i++)
        {
          'id': _busy(i),
          'first_name': 'Busy',
          'last_name': '$i',
          'avatar_url': null
        },
    ];
  }

  /// [perBusy] completed sessions in the last few days for each busy client,
  /// and one for the quiet client [quietDays] days ago.
  void sessions(int busy, int perBusy, {int quietDays = 60}) {
    var n = 0;
    server.tables['workout_sessions'] = [
      for (var i = 0; i < busy; i++)
        for (var k = 0; k < perBusy; k++)
          {
            'id': _id('s', n++),
            'user_id': _busy(i),
            'status': 'completed',
            'started_at': _daysAgo(k % 5, k % 60),
            'completed_at': _daysAgo(k % 5, k % 60),
          },
      {
        'id': _id('s', n++),
        'user_id': _quiet,
        'status': 'completed',
        'started_at': _daysAgo(quietDays),
        'completed_at': _daysAgo(quietDays),
      },
    ];
  }

  Future<List<ClientSignals>> triage() async {
    final c = ProviderContainer(overrides: [
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(coachTriageSignalsProvider, (_, __) {});
    return c.read(coachTriageSignalsProvider.future);
  }

  ClientSignals quietOf(List<ClientSignals> all) =>
      all.singleWhere((s) => s.clientId == _quiet);

  bool atRisk(ClientSignals s) =>
      triageFor(s, inactivityDays: 7, blockEndHorizonDays: 7)
          .any((i) => i.kind == TriageKind.atRisk);

  group('Triage · last session', () {
    test('control: fewer than 1000 rows — the quiet client is at risk',
        () async {
      clients(5);
      sessions(5, 100); // 501 rows
      final q = quietOf(await triage());
      expect(q.daysSinceLastSession, 60);
      expect(atRisk(q), isTrue);
    });

    test('control: exactly 1000 rows — the quiet client is still read',
        () async {
      clients(9);
      sessions(9, 111); // 999 + 1
      expect(server.tables['workout_sessions'], hasLength(1000));
      final q = quietOf(await triage());
      expect(q.daysSinceLastSession, 60);
    });

    test('more than 1000 newer rows: the quiet client is still at risk',
        () async {
      clients(11);
      sessions(11, 100); // 1100 newer rows, then the quiet client's
      final all = await triage();
      final q = quietOf(all);
      expect(q.daysSinceLastSession, 60,
          reason: "THE defect: the quiet client's last session was past the "
              '1000-row cap, read as "has not started"');
      expect(atRisk(q), isTrue,
          reason: 'THE defect: the client "At risk" exists for was not shown');
      expect(all.map((s) => s.clientId).toList(),
          [_quiet, for (var i = 0; i < 11; i++) _busy(i)],
          reason: "the roster's order is kept");
      for (final s in all.where((s) => s.clientId != _quiet)) {
        expect(s.daysSinceLastSession, 0, reason: 'busy clients unchanged');
      }
      final pages = server.asked['workout_sessions']!;
      expect(pages.first['order'], contains('id.asc'),
          reason: 'paged with a unique key last, so no row is read twice or '
              'skipped at a page boundary');
    });

    // M24 · M22-C08-F3: the read asks for nulls last; the fake put a null
    // first under `desc` (compared as the string 'null'). No test had a
    // null `started_at`, so nothing showed it.
    test(
        'a completed session with no started_at does not hide the dated one '
        '(nulls last)', () async {
      clients(1);
      sessions(1, 3);
      server.tables['workout_sessions']!.add({
        'id': _id('s', 999),
        'user_id': _quiet,
        'status': 'completed',
        'started_at': null,
        'completed_at': _daysAgo(1),
      });
      final q = quietOf(await triage());
      expect(q.daysSinceLastSession, 60,
          reason: 'the dated session is the newest one with a start; the '
              'null sorts after it');
    });

    test('a page that fails fails the read, it is not a short list', () async {
      clients(11);
      sessions(11, 100);
      server.failOnce.add(('workout_sessions', _maxRows));
      Object? thrown;
      try {
        await triage();
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isNotNull,
          reason: 'THE defect class: a cut-off answer was taken as the '
              'whole history');
      expect(failures, isNotEmpty, reason: 'and it is reported');
    });

    test('retried after a failed page, the read is whole', () async {
      clients(11);
      sessions(11, 100);
      server.failOnce.add(('workout_sessions', _maxRows));
      try {
        await triage();
      } catch (_) {}
      final q = quietOf(await triage());
      expect(q.daysSinceLastSession, 60);
    });

    test('a client with no profile and no rows is kept, with nothing claimed',
        () async {
      clients(11, quietHasProfile: false);
      sessions(11, 100);
      server.tables['workout_sessions']!
          .removeWhere((r) => r['user_id'] == _quiet);
      final q = quietOf(await triage());
      expect(q.clientName, isNull);
      expect(q.daysSinceLastSession, isNull,
          reason: 'no session at all is "has not started", as before');
    });
  });

  group('Triage · unreviewed check-ins and unanswered messages', () {
    test('a quiet client past 1000 newer check-ins still needs a review',
        () async {
      clients(11);
      sessions(0, 0);
      var n = 0;
      server.tables['weekly_checkins'] = [
        for (var i = 0; i < 11; i++)
          for (var k = 0; k < 100; k++)
            {
              'id': _id('w', n++),
              'user_id': _busy(i),
              'week_number': k,
              'notes': null,
              'submitted_at': _daysAgo(k % 5, k % 60),
              'reviewed_at': null,
            },
        {
          'id': _id('w', n++),
          'user_id': _quiet,
          'week_number': 7,
          'notes': 'Knee hurts',
          'submitted_at': _daysAgo(20),
          'reviewed_at': null,
        },
      ];
      final q = quietOf(await triage());
      expect(q.unrepliedCheckinWeek, 7,
          reason: "THE defect: the quiet client's check-in was past the cap");
      expect(q.unrepliedCheckinNote, 'Knee hurts');
    });

    test(
        "a client's question behind 1000 of the coach's own unread messages "
        'is still a reason to reply', () async {
      clients(0);
      sessions(0, 0);
      server.tables['conversations'] = [
        {'id': 'conv-q', 'participant_1': _coach, 'participant_2': _quiet},
      ];
      var n = 0;
      server.tables['messages'] = [
        for (var k = 0; k < 1001; k++)
          {
            'id': _id('m', n++),
            'conversation_id': 'conv-q',
            'sender_id': _coach,
            'content': 'Coach note $k',
            'is_read': false,
            'sent_at': _daysAgo(0, k % 60),
          },
        {
          'id': _id('m', n++),
          'conversation_id': 'conv-q',
          'sender_id': _quiet,
          'content': 'Can I swap Friday?',
          'is_read': false,
          'sent_at': _daysAgo(3),
        },
      ];
      final q = quietOf(await triage());
      expect(q.unansweredMessage, 'Can I swap Friday?',
          reason: "THE defect: the client's question was past the cap");
    });
  });

  group('Compliance roster', () {
    test('a quiet client past 1000 newer check-ins keeps their check-in credit',
        () async {
      clients(11);
      var n = 0;
      server.tables['weekly_checkins'] = [
        for (var i = 0; i < 11; i++)
          for (var k = 0; k < 100; k++)
            {
              'id': _id('w', n++),
              'user_id': _busy(i),
              'created_at': _daysAgo(k % 5, k % 60),
            },
        {'id': _id('w', n++), 'user_id': _quiet, 'created_at': _daysAgo(10)},
      ];
      final roster = await ComplianceService().getRoster();
      final q = roster.singleWhere((s) => s.clientId == _quiet);
      expect(q.daysSinceCheckin, isNotNull,
          reason: 'THE defect: read as "never checked in" (no credit)');
      expect(q.daysSinceCheckin, inInclusiveRange(9, 10));
    });

    test("a client's action items past the first 1000 rows are counted",
        () async {
      clients(11);
      var n = 0;
      server.tables['action_items'] = [
        for (var i = 0; i < 11; i++)
          for (var k = 0; k < 100; k++)
            {'id': _id('a', n++), 'client_id': _busy(i), 'status': 'completed'},
        for (final st in ['completed', 'completed', 'pending'])
          {'id': _id('a', n++), 'client_id': _quiet, 'status': st},
      ];
      final roster = await ComplianceService().getRoster();
      final q = roster.singleWhere((s) => s.clientId == _quiet);
      expect(q.actionCompletion, closeTo(2 / 3, 1e-9),
          reason: "THE defect: the client's items were past the cap");
      expect(server.asked['action_items']!.first['order'], contains('id.asc'));
    });

    test('control: under the cap the roster is as before', () async {
      clients(3);
      server.tables['action_items'] = [
        {'id': 'a1', 'client_id': _quiet, 'status': 'completed'},
        {'id': 'a2', 'client_id': _quiet, 'status': 'pending'},
      ];
      server.tables['weekly_checkins'] = [
        {'id': 'w1', 'user_id': _quiet, 'created_at': _daysAgo(3)},
      ];
      final roster = await ComplianceService().getRoster();
      final q = roster.singleWhere((s) => s.clientId == _quiet);
      expect(q.actionCompletion, 0.5);
      expect(q.daysSinceCheckin, inInclusiveRange(2, 3));
      expect(roster, hasLength(4));
    });
  });

  group('readFirstPerKey', () {
    // 2,500 rows, newest first: key k0 owns the first 1,200, then k1, k2.
    void rows() {
      server.tables['t'] = [
        for (var i = 0; i < 2500; i++)
          {
            'id': _id('t', i),
            'k': i < 1200 ? 'k0' : (i < 2400 ? 'k1' : 'k2'),
            'at': (100000 - i).toString().padLeft(6, '0'),
          },
      ];
    }

    PostgrestTransformBuilder<PostgrestList> q() => Supabase.instance.client
        .from('t')
        // M24 · M22-C08-F3 (fixture): `id` selected, as these tests read it
        // back; the fake now returns only what is selected.
        .select('id, k, at')
        .order('at', ascending: false)
        .order('id', ascending: true);

    test('every key, from the page it is first seen on, and no further',
        () async {
      rows();
      final got = await readFirstPerKey(q,
          keyOf: (r) => r['k'] as String?, wanted: {'k0', 'k1'});
      expect(got.keys, unorderedEquals(['k0', 'k1']));
      expect(got['k0']!['id'], _id('t', 0));
      expect(got['k1']!['id'], _id('t', 1200), reason: 'its newest row');
      expect(server.asked['t'], hasLength(2),
          reason: 'stops once every wanted key is seen');
    });

    test('a key never seen reads to the end, then is absent', () async {
      rows();
      final got = await readFirstPerKey(q,
          keyOf: (r) => r['k'] as String?, wanted: {'k2', 'nobody'});
      expect(got.keys, ['k2']);
      expect(got['k2']!['id'], _id('t', 2400));
      expect(server.asked['t'], hasLength(3), reason: 'until a short page');
    });

    test('rows whose key is null count for nothing', () async {
      rows();
      final got = await readFirstPerKey(q,
          keyOf: (r) => r['k'] == 'k0' ? null : r['k'] as String?,
          wanted: {'k0', 'k1'});
      expect(got.keys, ['k1']);
    });

    test('beforeNextPage can stop the read before a later page is asked',
        () async {
      rows();
      var calls = 0;
      Object? thrown;
      try {
        await readFirstPerKey(q,
            keyOf: (r) => r['k'] as String?,
            wanted: {'k0', 'k1'},
            beforeNextPage: () {
              calls++;
              throw StateError('signed out');
            });
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isA<StateError>());
      expect(calls, 1);
      expect(server.asked['t'], hasLength(1),
          reason: 'no page goes out after the check fails');
    });

    test('nothing wanted, nothing asked', () async {
      rows();
      final got =
          await readFirstPerKey(q, keyOf: (r) => r['k'] as String?, wanted: {});
      expect(got, isEmpty);
      expect(server.asked['t'], isNull);
    });
  });
  // ── Added from the independent review (FIX_REVIEW_C08 F1): each of these
  // protections could be removed with every test above still green.
  group('Every paged read (roster, and the triage tie-break)', () {
    String day(int d) => DateTime(_now.year, _now.month, _now.day - d)
        .toIso8601String()
        .split('T')[0];
    test('scores past the first 1000 rows are averaged', () async {
      clients(150);
      var n = 0;
      server.tables['daily_scores'] = [
        for (var i = 0; i < 150; i++)
          for (var d = 0; d < 7; d++)
            {
              'id': _id('d', n++),
              'user_id': _busy(i),
              'total_score': 90,
              'score_date': day(d)
            },
        {
          'id': _id('d', n++),
          'user_id': _quiet,
          'total_score': 40,
          'score_date': day(1)
        },
      ];
      final q = (await ComplianceService().getRoster())
          .singleWhere((s) => s.clientId == _quiet);
      expect(q.avgScore, 40);
    });
    test('workouts past the first 1000 rows are counted', () async {
      clients(150);
      var n = 0;
      server.tables['workout_sessions'] = [
        for (var i = 0; i < 150; i++)
          for (var k = 0; k < 7; k++)
            {
              'id': _id('s', n++),
              'user_id': _busy(i),
              'status': 'completed',
              'completed_at': DateTime.now().toUtc().toIso8601String()
            },
        for (var k = 0; k < 2; k++)
          {
            'id': _id('s', n++),
            'user_id': _quiet,
            'status': 'completed',
            'completed_at': DateTime.now().toUtc().toIso8601String()
          },
      ];
      final q = (await ComplianceService().getRoster())
          .singleWhere((s) => s.clientId == _quiet);
      expect(q.workoutsThisWeek, 2);
    });
    test('goals past the first 1000 rows are counted', () async {
      clients(11);
      var n = 0;
      server.tables['goals'] = [
        for (var i = 0; i < 11; i++)
          for (var k = 0; k < 100; k++)
            {
              'id': _id('g', n++),
              'client_id': _busy(i),
              'status': 'active',
              'type': 'x',
              'start_value': 0,
              'current_value': 0,
              'target_value': 10
            },
        {
          'id': _id('g', n++),
          'client_id': _quiet,
          'status': 'active',
          'type': 'x',
          'start_value': 0,
          'current_value': 8,
          'target_value': 10
        },
      ];
      final q = (await ComplianceService().getRoster())
          .singleWhere((s) => s.clientId == _quiet);
      expect(q.goalsTotal, 1);
      expect(q.goalsOnTrack, 1);
    });
    test('triage: tie-broken order is on every paged read', () async {
      clients(1);
      sessions(1, 1);
      server.tables['weekly_checkins'] = [
        {
          'id': 'w1',
          'user_id': _quiet,
          'week_number': 1,
          'notes': null,
          'submitted_at': _daysAgo(1),
          'reviewed_at': null,
          'created_at': _daysAgo(1)
        },
      ];
      server.tables['conversations'] = [
        {'id': 'conv-q', 'participant_1': _coach, 'participant_2': _quiet},
      ];
      server.tables['messages'] = [
        {
          'id': 'm1',
          'conversation_id': 'conv-q',
          'sender_id': _quiet,
          'content': 'hi',
          'is_read': false,
          'sent_at': _daysAgo(1)
        },
      ];
      await triage();
      for (final t in ['weekly_checkins', 'workout_sessions', 'messages']) {
        expect(server.asked[t]!.first['order'], endsWith('id.asc.nullslast'),
            reason: t);
      }
      await ComplianceService().getRoster();
      for (final t in [
        'weekly_checkins',
        'daily_scores',
        'workout_sessions',
        'action_items',
        'goals'
      ]) {
        expect(server.asked[t]!.last['order'], endsWith('id.asc.nullslast'),
            reason: t);
      }
    });
  });

  // It signs the coach out; setUp signs the coach back in for the next test.
  group('Triage · account switch mid-paging', () {
    test('triage sessions: signed out after page 1 -> no page 2, read fails',
        () async {
      clients(11);
      sessions(11, 100);
      server.onRequest = (table, offset) async {
        if (table == 'workout_sessions' && offset == 0) {
          await Supabase.instance.client.auth
              .signOut(scope: SignOutScope.local);
        }
      };
      Object? thrown;
      try {
        await triage();
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isNotNull);
      expect(server.asked['workout_sessions'], hasLength(1),
          reason: 'no page asked after the account left');
    });
  });
}
