import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/read_all_rows.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/compliance/data/compliance_service.dart';
import 'package:circle_fitness/features/compliance/domain/compliance_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 3 · batch FIKD · F.
//
// M22-C08-F6 · the compliance roster had no account check between pages
// (M22 review FIX_REVIEW_C08 F6). readAllRows took no `beforeNextPage`, so
// once the coach signed out, or another coach signed in, during a paged
// read, the roster kept asking for the next pages and then for every later
// table: requests sent under the next account's token, carrying the last
// coach's client ids. The provider threw the answer away afterwards, so
// nothing was SHOWN; the requests went out all the same. readAllRows now
// takes an optional `beforeNextPage` (as readFirstPerKey does) and the
// roster passes its owner check to every paged read and asks it between
// reads, as the triage does (`_stillMine`).
//
// M23-C08H-EDGE · the paging edge cases the C08H review mapped as partial
// (FIX_REVIEW_C08H, "Item 3 edge-case map"):
//   - account switch: only sign-out was exercised; here ANOTHER coach signs
//     in mid-read;
//   - duplicates: the fake sorted ties the same way on every request, so a
//     missing `id` tie-break was caught only by order-string assertions.
//     This fake orders rows that tie on every ORDER BY key differently from
//     one request to the next, as PostgreSQL may (no order is defined for
//     them), so a missing tie-break really skips a row;
//   - an empty readFirstPerKey (wanted keys, no rows) was covered only
//     implicitly.
// Test-only: these pass on the code before this batch apart from the F6
// group; the EDGE tests are mutation-verified (notes.md).
//
// The harness is the M23 file's (m23_coach_paging_hardening_test.dart): an
// in-memory PostgREST that projects `select`, honours order (with nulls
// placed as PostgreSQL places them), offset and limit, and answers at most
// [_maxRows] rows.
// HOW TO SEE IT FAIL (F6): read_all_rows.dart and compliance_service.dart
// from cplus-run/mission24/impl/I3_FIKD/before/.

const _maxRows = 1000;
const _coach = '00000000-0000-4000-8000-0000000c0ac4';
const _coachB = '00000000-0000-4000-8000-0000000c0ac5';
// Sorts before every busy client's id, so it is the lowest id of a table.
const _quiet = '00000000-0000-4000-8000-00000000a000';
String _busy(int i) =>
    '00000000-0000-4000-8000-0000000b${i.toString().padLeft(4, '0')}';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt(String sub) {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': sub,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

String _sessionOf(String uid) => jsonEncode({
      'access_token': _jwt(uid),
      'token_type': 'bearer',
      'expires_in': 315360000,
      'refresh_token': 'test-refresh-$uid',
      'user': {
        'id': uid,
        'app_metadata': {},
        'user_metadata': {},
        'aud': 'authenticated',
        'created_at': '2026-01-01T00:00:00Z',
      },
    });

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => _sessionOf(_coach);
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

  /// Every table request, in the order sent, with the account whose token
  /// it carried (null: the anon key).
  final sent = <(String table, int offset, String? as)>[];

  /// Runs before a table request is answered (e.g. to sign out mid-read).
  Future<void> Function(String table, int offset)? onRequest;

  /// Rows that tie on every ORDER BY key come back in a different order on
  /// each request of a table: by `id` descending on the 1st, 3rd, ...
  /// request, ascending on the others. PostgreSQL defines no order for such
  /// rows, so two requests of one paged read need not agree on it.
  bool unstableTies = false;

  /// The fake's own stop: no read may ask one table more than this.
  static const pageCap = 25;

  void clear() {
    tables.clear();
    asked.clear();
    sent.clear();
    onRequest = null;
    unstableTies = false;
  }

  static String? _subject(http.BaseRequest r) {
    final auth = r.headers['Authorization'] ?? r.headers['authorization'];
    final parts = auth?.split(' ').last.split('.');
    if (parts == null || parts.length != 3) return null;
    try {
      final claims = jsonDecode(
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      return claims is Map && claims['role'] == 'authenticated'
          ? claims['sub'] as String?
          : null;
    } on FormatException {
      return null;
    }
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
    if (path.contains('/auth/')) return _json({}, request);
    (asked[table] ??= []).add(q);
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    sent.add((table, offset, _subject(request)));
    if (path.contains('/rpc/')) {
      await onRequest?.call(table, 0);
      return _json([], request);
    }
    if (asked[table]!.length > pageCap) {
      throw StateError('fake: $table asked more than $pageCap times');
    }
    final requestNo = asked[table]!.length;
    await onRequest?.call(table, offset);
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
          final desc = k.contains('desc');
          // PostgreSQL: NULLS FIRST is the default for DESC, LAST for ASC.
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
        if (!unstableTies) return 0;
        final byId = '${a['id']}'.compareTo('${b['id']}');
        return requestNo.isOdd ? -byId : byId;
      });
    }
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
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

/// What the roster computes for a row [_daysAgo] ([days]): whole 24-hour
/// periods since it, as `compliance_service.dart` does.
int _wholeDaysAgo(int days) =>
    DateTime.now().difference(DateTime.parse(_daysAgo(days))).inDays;

String _id(String prefix, int n) => '$prefix-${n.toString().padLeft(6, '0')}';

void main() {
  final server = _Server();
  late List<AppFailure> failures;
  GoTrueClient auth() => Supabase.instance.client.auth;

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

  // Some tests sign the coach out or sign coach B in; every test starts
  // signed in as the coach whatever ran before it.
  setUp(() async {
    if (auth().currentUser?.id != _coach) {
      await auth().recoverSession(_sessionOf(_coach));
    }
    server.clear();
    failures = [];
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

  Future<void> signInB() => auth().recoverSession(_sessionOf(_coachB));
  Future<void> signOut() => auth().signOut(scope: SignOutScope.local);

  /// The coach's active clients: [_quiet] first, then [busy] busy ones.
  void clients(int busy) {
    final ids = [_quiet, for (var i = 0; i < busy; i++) _busy(i)];
    server.tables['coach_client_relationships'] = [
      for (final id in ids)
        {'coach_id': _coach, 'client_id': id, 'status': 'active'},
    ];
    server.tables['user_profiles'] = [
      for (final id in ids)
        {'id': id, 'first_name': 'C', 'last_name': id, 'avatar_url': null},
    ];
  }

  Future<List<ClientSignals>> triage() async {
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(auth().currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(coachTriageSignalsProvider, (_, __) {});
    return c.read(coachTriageSignalsProvider.future);
  }

  /// The roster through its provider, as the screen reads it: the summaries,
  /// or what the read threw.
  Future<(List<ComplianceSummary>?, Object?)> roster() async {
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(auth().currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(complianceRosterProvider, (_, __) {});
    try {
      return (await c.read(complianceRosterProvider.future), null);
    } catch (e) {
      return (null, e);
    }
  }

  /// Every roster source filled, scores past two pages: 2,500 rows.
  void everyRosterSource() {
    clients(1);
    server.tables['daily_scores'] = [
      for (var i = 0; i < 2500; i++)
        {
          'id': _id('d', i),
          'user_id': i.isEven ? _quiet : _busy(0),
          'total_score': 40 + i % 50,
          'score_date': _daysAgo(i % 7).substring(0, 10),
        },
    ];
    server.tables['workout_sessions'] = [
      {
        'id': 's-1',
        'user_id': _quiet,
        'status': 'completed',
        'completed_at': _daysAgo(0),
      },
    ];
    server.tables['weekly_checkins'] = [
      {'id': 'w-1', 'user_id': _quiet, 'created_at': _daysAgo(2)},
    ];
    server.tables['action_items'] = [
      {'id': 'a-1', 'client_id': _quiet, 'status': 'completed'},
    ];
    server.tables['goals'] = [
      {
        'id': 'g-1',
        'client_id': _quiet,
        'status': 'active',
        'type': 'weight',
        'start_value': 80,
        'current_value': 78,
        'target_value': 75,
      },
    ];
  }

  const laterRosterTables = [
    'workout_sessions',
    'weekly_checkins',
    'action_items',
    'goals',
  ];

  /// [table] (one of [laterRosterTables]) with 2,500 rows, so it is read in
  /// three pages. For check-ins the newest 2,500 are the busy client's and
  /// the quiet client's one check-in is the oldest, so readFirstPerKey has
  /// not seen every wanted client until page 3.
  void pagesOf(String table) {
    final rows = <Map<String, Object?>>[
      for (var i = 0; i < 2500; i++)
        switch (table) {
          'workout_sessions' => {
              'id': _id('s', i),
              'user_id': i.isEven ? _quiet : _busy(0),
              'status': 'completed',
              'completed_at': _daysAgo(0),
            },
          'weekly_checkins' => {
              'id': _id('w', i),
              'user_id': _busy(0),
              'created_at': _daysAgo(1),
            },
          'action_items' => {
              'id': _id('a', i),
              'client_id': i.isEven ? _quiet : _busy(0),
              'status': 'completed',
            },
          'goals' => {
              'id': _id('g', i),
              'client_id': i.isEven ? _quiet : _busy(0),
              'status': 'active',
              'type': 'weight',
              'start_value': 80,
              'current_value': 78,
              'target_value': 75,
            },
          _ => throw ArgumentError(table),
        },
      if (table == 'weekly_checkins')
        {'id': 'w-quiet', 'user_id': _quiet, 'created_at': _daysAgo(30)},
    ];
    server.tables[table] = rows;
  }

  List<int> offsetsOf(String table) => [
        for (final (t, o, _) in server.sent)
          if (t == table) o
      ];

  group('F6 · Compliance roster · the account changes mid-paging', () {
    for (final (who, change) in [
      ('the coach signs out', signOut),
      ('coach B signs in', signInB),
    ]) {
      test(
          '$who while scores page 2 is answered: no page 3, and no later '
          'table is asked', () async {
        everyRosterSource();
        var once = false;
        server.onRequest = (table, offset) async {
          if (table == 'daily_scores' && offset == 1000 && !once) {
            once = true;
            await change();
          }
        };
        final (summaries, thrown) = await roster();
        expect(once, isTrue, reason: 'premise: scores page 2 was asked');
        expect(summaries, isNull, reason: 'the roster is nobody\'s');
        expect('$thrown', contains('signed-in account changed'));
        expect(offsetsOf('daily_scores'), [0, 1000],
            reason: 'THE defect: page 3 (offset 2000) went out after the '
                'account had changed');
        for (final t in laterRosterTables) {
          expect(server.asked[t], isNull,
              reason: 'THE defect: $t was asked after the account changed, '
                  'with the last coach\'s client ids');
        }
        expect(server.sent.where((s) => s.$3 != _coach), isEmpty,
            reason: 'nothing is asked as the next account (or as nobody)');
      });
    }

    // M24 · I3_JR · REVIEW_I3_FIKD N-4: the same for each later paged
    // source. Only `daily_scores` paged in the fixtures above (the others had
    // one row), so dropping `beforeNextPage: stillMine` from any of these
    // four reads passed: their page 2 was never followed by a page 3.
    // Test only (the hooks exist); each has a mutant that drops it (notes.md).
    for (final (i, table) in laterRosterTables.indexed) {
      for (final (who, change) in [
        ('the coach signs out', signOut),
        ('coach B signs in', signInB),
      ]) {
        test(
            'N-4 · $who while $table page 2 is answered: no page 3, and no '
            'later table is asked', () async {
          everyRosterSource();
          pagesOf(table);
          var once = false;
          server.onRequest = (t, offset) async {
            if (t == table && offset == 1000 && !once) {
              once = true;
              await change();
            }
          };
          final (summaries, thrown) = await roster();
          expect(once, isTrue, reason: 'premise: $table page 2 was asked');
          expect(summaries, isNull, reason: 'the roster is nobody\'s');
          expect('$thrown', contains('signed-in account changed'));
          expect(offsetsOf(table), [0, 1000],
              reason: 'page 3 (offset 2000) of $table went out after the '
                  'account had changed');
          for (final later in laterRosterTables.skip(i + 1)) {
            expect(server.asked[later], isNull,
                reason: '$later was asked after the account changed');
          }
          expect(server.sent.where((s) => s.$3 != _coach), isEmpty,
              reason: 'nothing is asked as the next account (or as nobody)');
        });
      }
    }

    test(
        'N-4 · control: each later source past two pages, no change — '
        'every page of each', () async {
      everyRosterSource();
      for (final table in laterRosterTables) {
        pagesOf(table);
      }
      final (summaries, thrown) = await roster();
      expect(thrown, isNull);
      expect(summaries, hasLength(2));
      for (final table in laterRosterTables) {
        expect(offsetsOf(table), [0, 1000, 2000], reason: table);
      }
      final quiet = summaries!.singleWhere((s) => s.clientId == _quiet);
      expect(quiet.daysSinceCheckin, _wholeDaysAgo(30),
          reason: "the quiet client's only check-in is on page 3");
    });

    test('signed out while profiles are answered: no scores are asked',
        () async {
      everyRosterSource();
      server.onRequest = (table, offset) async {
        if (table == 'user_profiles') await signOut();
      };
      final (summaries, thrown) = await roster();
      expect(summaries, isNull);
      expect('$thrown', contains('signed-in account changed'));
      expect(server.asked['daily_scores'], isNull,
          reason: 'the check is asked between reads, not only between pages');
    });

    test('control: no change — every page and every table, as before',
        () async {
      everyRosterSource();
      final (summaries, thrown) = await roster();
      expect(thrown, isNull);
      expect(summaries, hasLength(2));
      expect(offsetsOf('daily_scores'), [0, 1000, 2000]);
      for (final t in laterRosterTables) {
        expect(server.asked[t], hasLength(1), reason: '$t asked once');
      }
      final quiet = summaries!.singleWhere((s) => s.clientId == _quiet);
      expect(quiet.workoutsThisWeek, 1);
      expect(quiet.daysSinceCheckin, _wholeDaysAgo(2));
      expect(quiet.actionCompletion, 1.0);
    });
  });

  group('EDGE · another coach signs in mid-read (triage)', () {
    /// [perBusy] completed sessions in the last few days for each busy
    /// client, and one for the quiet client 60 days ago: past page 1.
    void sessions(int busy, int perBusy) {
      var n = 0;
      server.tables['workout_sessions'] = [
        for (var i = 0; i < busy; i++)
          for (var k = 0; k < perBusy; k++)
            {
              'id': _id('s', n++),
              'user_id': _busy(i),
              'status': 'completed',
              'started_at': _daysAgo(k % 5, k % 60),
            },
        {
          'id': _id('s', n++),
          'user_id': _quiet,
          'status': 'completed',
          'started_at': _daysAgo(60),
        },
      ];
    }

    test(
        'coach B signs in while sessions page 1 is answered: page 2 is never '
        'asked, nor anything after it', () async {
      clients(11);
      sessions(11, 100);
      var once = false;
      server.onRequest = (table, offset) async {
        if (table == 'workout_sessions' && offset == 0 && !once) {
          once = true;
          await signInB();
        }
      };
      Object? thrown;
      try {
        await triage();
      } catch (e) {
        thrown = e;
      }
      expect(once, isTrue, reason: 'premise: sessions page 1 was asked');
      expect(auth().currentUser?.id, _coachB, reason: 'premise: B is in');
      expect('$thrown', contains('signed-in account changed'));
      expect(offsetsOf('workout_sessions'), [0],
          reason: "page 2 would go out as B, with A's client ids");
      expect(server.asked['conversations'], isNull);
      expect(server.sent.where((s) => s.$3 == _coachB), isEmpty,
          reason: 'nothing at all is asked with B\'s token');
    });

    test('control: no switch, the quiet client is read from page 2', () async {
      clients(11);
      sessions(11, 100);
      final all = await triage();
      expect(all.singleWhere((s) => s.clientId == _quiet).daysSinceLastSession,
          60);
      expect(offsetsOf('workout_sessions'), [0, 1000]);
    });
  });

  group('EDGE · rows that tie on the order key (a real tie-break)', () {
    test(
        'compliance: 1,500 check-ins at one instant — the quiet client\'s is '
        'still read (the id tie-break)', () async {
      clients(1);
      final at = _daysAgo(3);
      server.tables['weekly_checkins'] = [
        // The lowest id of the table.
        {'id': 'a-quiet', 'user_id': _quiet, 'created_at': at},
        for (var i = 0; i < 1500; i++)
          {'id': _id('wc', i), 'user_id': _busy(0), 'created_at': at},
      ];
      server.unstableTies = true;
      final (summaries, thrown) = await roster();
      expect(thrown, isNull);
      final quiet = summaries!.singleWhere((s) => s.clientId == _quiet);
      expect(quiet.daysSinceCheckin, _wholeDaysAgo(3),
          reason: 'without the tie-break the two pages disagree on the order '
              'of the tied rows, and the quiet client\'s row is in neither');
    });

    test(
        'triage: 1,100 sessions at one instant — the quiet client\'s last '
        'session is still read (the id tie-break)', () async {
      clients(11);
      final at = _daysAgo(9);
      server.tables['workout_sessions'] = [
        {
          'id': 'a-quiet', // the lowest id of the table
          'user_id': _quiet,
          'status': 'completed',
          'started_at': at,
        },
        for (var i = 0; i < 1100; i++)
          {
            'id': _id('s', i),
            'user_id': _busy(i % 11),
            'status': 'completed',
            'started_at': at,
          },
      ];
      server.unstableTies = true;
      final all = await triage();
      expect(
          all.singleWhere((s) => s.clientId == _quiet).daysSinceLastSession, 9,
          reason: 'without the tie-break the quiet client is read as having '
              'no session at all');
    });

    test('control: the fake really does reorder ties between requests',
        () async {
      server.tables['t'] = [
        for (var i = 0; i < 1500; i++) {'id': _id('t', i), 'at': 'same'},
      ];
      server.unstableTies = true;
      final rows = await readAllRows(() => Supabase.instance.client
          .from('t')
          .select('id, at')
          .order('at', ascending: false));
      // M25 · FIX4 · M25-DI-03: premise corrected. readAllRows now keeps a
      // row whose `id` it has already read once, so the rows read twice no
      // longer make up the count of 1500; that two pages were read is asked
      // of the requests. The skipped rows are still the proof.
      expect(server.sent.where((s) => s.$1 == 't').map((s) => s.$2),
          [0, 1000],
          reason: 'premise: two pages');
      expect(rows.map((r) => r['id']).toSet().length, lessThan(1500),
          reason: 'without a unique key last, rows are read twice and '
              'others skipped: what the tie-break prevents');
    });
  });

  group('EDGE · readFirstPerKey with keys wanted and no rows', () {
    PostgrestTransformBuilder<PostgrestList> rowsOf() =>
        Supabase.instance.client
            .from('t')
            .select('id, k')
            .order('id', ascending: true);

    test('an empty table answers nothing, in one request', () async {
      server.tables['t'] = [];
      final got = await readFirstPerKey(rowsOf,
          keyOf: (r) => r['k'] as String?, wanted: {'k0', 'k1'});
      expect(got, isEmpty);
      expect(offsetsOf('t'), [0], reason: 'an empty page is the last page');
    });

    test('a table with none of the wanted keys reads to its end, once',
        () async {
      server.tables['t'] = [
        for (var i = 0; i < 1200; i++) {'id': _id('t', i), 'k': 'other'},
      ];
      final got = await readFirstPerKey(rowsOf,
          keyOf: (r) => r['k'] as String?, wanted: {'k0'});
      expect(got, isEmpty);
      expect(offsetsOf('t'), [0, 1000]);
    });

    test('the roster: clients with no check-in have none, read once', () async {
      clients(3);
      final (summaries, thrown) = await roster();
      expect(thrown, isNull);
      expect(summaries!.map((s) => s.daysSinceCheckin).toSet(), {null});
      expect(server.asked['weekly_checkins'], hasLength(1));
    });
  });
}
