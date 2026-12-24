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

// M23 · Item 3 (C-08 hardening). Mission 22 paged the coach triage and
// compliance reads (readFirstPerKey / readAllRows). Its review left:
//
//  - T10: removing the `_stillMine` after the sessions read survived every
//    test. The check stops the chain the moment the account leaves; without
//    it one more request (`conversations`) went out as the next account,
//    about the last one's clients. A test gap, not a live defect (the read
//    still failed one step later). Here every step of the chain is covered.
//  - Paging that does not advance: a server answering every offset with the
//    same full page was asked again and again without end. Both paged reads
//    now stop with an error at the first repeated full page, for reads that
//    select their `id` (the C-08 triage and compliance reads now do; reads
//    without it are not checked, see read_all_rows.dart `_samePage`).
//  - The compliance roster across a change of account: shown to be nobody's.
//  - Termination and request counts at 0 / 999 / 1000 / 2001 rows.
//
// The harness is the M22 file's (m22_coach_reads_past_max_rows_test.dart),
// with a server that can ignore `offset`.
//
// HOW TO SEE IT FAIL: lib/core/utils/read_all_rows.dart from
// cplus-run/mission23/before_copies/item3_C08/ (the two "repeats a full page"
// tests). The account-leaves tests pass on that code; they are mutation-
// verified (cplus-run/mission23/focused/C08_mutants_final/summary.txt).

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

  /// A server that answers every offset as if it were 0.
  bool ignoreOffset = false;

  /// The fake's own stop: no read may ask one table more than this.
  static const pageCap = 25;

  void clear() {
    tables.clear();
    asked.clear();
    failOnce.clear();
    onRequest = null;
    ignoreOffset = false;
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
    if (path.contains('/rpc/')) {
      await onRequest?.call(table, 0);
      return _json([], request);
    }
    if (asked[table]!.length > pageCap) {
      throw StateError('fake: $table asked more than $pageCap times');
    }
    final offset = ignoreOffset ? 0 : int.tryParse(q['offset'] ?? '') ?? 0;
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
          final c = '${a[k[0]]}'.compareTo('${b[k[0]]}');
          if (c != 0) return k.contains('desc') ? -c : c;
        }
        return 0;
      });
    }
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
    // Only the selected columns come back, as from PostgREST: two different
    // rows can be identical in them (M23 review C08H P2-1).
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

  // Some tests sign the coach out; every test starts signed in as the
  // coach whatever ran before it.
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

  /// Every triage source filled, so each read in the chain is asked: two
  /// clients, a session, an unreviewed check-in, an unread question in a
  /// thread with the coach, an active assignment of a 4-week programme.
  void everySource() {
    clients(1);
    sessions(1, 3);
    server.tables['weekly_checkins'] = [
      {
        'id': 'w-1',
        'user_id': _quiet,
        'week_number': 3,
        'notes': 'ok',
        'submitted_at': _daysAgo(1),
        'reviewed_at': null,
      },
    ];
    server.tables['conversations'] = [
      {'id': 'cv-1', 'participant_1': _coach, 'participant_2': _quiet},
    ];
    server.tables['messages'] = [
      {
        'id': 'm-1',
        'conversation_id': 'cv-1',
        'sender_id': _quiet,
        'content': 'a question',
        'is_read': false,
        'sent_at': _daysAgo(1),
      },
    ];
    server.tables['workout_program_assignments'] = [
      {
        'client_id': _quiet,
        'program_id': 'p-1',
        'start_date': _daysAgo(10).substring(0, 10),
        'status': 'active',
      },
    ];
    server.tables['workout_programs'] = [
      {'id': 'p-1', 'plan': null, 'duration_weeks': 4},
    ];
  }

  // The read order of `_triageFor`, each step with the request that follows
  // it. A `_stillMine` after every step stops the chain there.
  const chain = [
    ('coach_client_relationships', 'user_profiles'),
    ('user_profiles', 'weekly_checkins'),
    ('weekly_checkins', 'workout_sessions'),
    ('workout_sessions', 'conversations'), // M22 review: T10 survived here
    ('conversations', 'messages'),
    ('messages', 'workout_program_assignments'),
    ('workout_program_assignments', 'workout_programs'),
    ('workout_programs', 'coach_client_ai_signals'),
  ];

  group('Triage · the account leaves at each step', () {
    test('control: with every source filled, every step is asked', () async {
      everySource();
      final all = await triage();
      expect(all, hasLength(2));
      for (final (step, next) in chain) {
        expect(server.asked[step], isNotNull, reason: 'premise: $step asked');
        expect(server.asked[next], isNotNull, reason: 'premise: $next asked');
      }
    });

    for (final (step, next) in chain) {
      test('signed out while $step is answered: $next is never asked',
          () async {
        everySource();
        var once = false;
        server.onRequest = (table, offset) async {
          if (table == step && !once) {
            once = true;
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
        expect(once, isTrue, reason: 'premise: $step was asked');
        expect(thrown, isNotNull, reason: 'the read fails; nothing is shown');
        expect(server.asked[next], isNull,
            reason: 'nothing more is asked once the account has left '
                '(as the next account, about the last one\'s clients)');
      });
    }

    test(
        'signed out while coach_client_ai_signals (the last read) is '
        'answered: the read fails, it is not returned as the coach\'s',
        () async {
      everySource();
      var once = false;
      server.onRequest = (table, offset) async {
        if (table == 'coach_client_ai_signals' && !once) {
          once = true;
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
      expect(once, isTrue, reason: 'premise: the last read was asked');
      expect(thrown, isA<StateError>(),
          reason: 'a read the account left during is not an answer');
    });
  });

  group('Compliance roster · the account leaves mid-paging', () {
    test('signed out during the scores read: the roster is nobody\'s',
        () async {
      clients(2);
      server.tables['daily_scores'] = [
        for (var i = 0; i < 2500; i++)
          {
            'id': _id('d', i),
            'user_id': i.isEven ? _quiet : _busy(0),
            'total_score': 40 + i % 50,
            'score_date': _daysAgo(i % 7).substring(0, 10),
          },
      ];
      var once = false;
      server.onRequest = (table, offset) async {
        if (table == 'daily_scores' && offset == 1000 && !once) {
          once = true;
          await Supabase.instance.client.auth
              .signOut(scope: SignOutScope.local);
        }
      };
      final c = ProviderContainer(overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
      ]);
      addTearDown(c.dispose);
      c.listen(complianceRosterProvider, (_, __) {});
      Object? thrown;
      List<ComplianceSummary>? roster;
      try {
        roster = await c.read(complianceRosterProvider.future);
      } catch (e) {
        thrown = e;
      }
      expect(once, isTrue, reason: 'premise: a second scores page was asked');
      expect(roster, isNull,
          reason: 'no roster built across the change is shown as anyone\'s');
      expect(thrown, isA<StateError>());
      expect('$thrown', contains('signed-in account changed'),
          reason: 'stopped by the account check, not by anything else');
    });
  });

  // M23 review C08H N1: the C-08 reads select their `id`, so the guard
  // covers them, not only the bare helper.
  group('The C-08 reads · a server that repeats a full page', () {
    test('triage: the check-ins read stops at the repeat', () async {
      clients(1);
      server.tables['weekly_checkins'] = [
        for (var i = 0; i < 1500; i++)
          {
            'id': _id('wc', i),
            'user_id': _busy(0),
            'week_number': i,
            'notes': null,
            'submitted_at': _daysAgo(1 + i % 30),
            'reviewed_at': null,
          },
      ];
      server.ignoreOffset = true;
      Object? thrown;
      try {
        await triage();
      } catch (e) {
        thrown = e;
      }
      expect('$thrown', contains('did not advance'));
      expect(server.asked['weekly_checkins'], hasLength(2),
          reason: 'the quiet client is never seen, so without the guard the '
              'same page is asked again and again');
    });

    test('compliance: the scores read stops at the repeat', () async {
      clients(1);
      server.tables['daily_scores'] = [
        for (var i = 0; i < 1500; i++)
          {
            'id': _id('d', i),
            'user_id': _busy(0),
            'total_score': 40 + i % 50,
            'score_date': _daysAgo(i % 7).substring(0, 10),
          },
      ];
      server.ignoreOffset = true;
      final c = ProviderContainer(overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
      ]);
      addTearDown(c.dispose);
      c.listen(complianceRosterProvider, (_, __) {});
      Object? thrown;
      try {
        await c.read(complianceRosterProvider.future);
      } catch (e) {
        thrown = e;
      }
      expect('$thrown', contains('did not advance'));
      expect(server.asked['daily_scores'], hasLength(2));
    });
  });

  group('Paged reads · they end', () {
    PostgrestTransformBuilder<PostgrestList> rowsOf() =>
        Supabase.instance.client
            .from('t')
            .select('id, k')
            .order('id', ascending: true);

    void table(int n, {int keys = 1}) => server.tables['t'] = [
          for (var i = 0; i < n; i++) {'id': _id('t', i), 'k': 'k${i % keys}'},
        ];

    for (final (n, pages) in [(0, 1), (999, 1), (1000, 2), (2001, 3)]) {
      test('readAllRows over $n rows: every row once, in $pages request(s)',
          () async {
        table(n);
        final rows = await readAllRows(rowsOf);
        expect(rows, hasLength(n));
        expect(rows.map((r) => r['id']).toSet(), hasLength(n),
            reason: 'no row read twice');
        expect(server.asked['t'], hasLength(pages));
      });
    }

    test('readAllRows: a later page that fails fails the read', () async {
      table(2500);
      server.failOnce.add(('t', 2000));
      await expectLater(
          readAllRows(rowsOf), throwsA(isA<PostgrestException>()));
      expect(server.asked['t'], hasLength(3));
    });

    test('readAllRows: a server that repeats a full page is not read forever',
        () async {
      table(1500);
      server.ignoreOffset = true;
      Object? thrown;
      try {
        await readAllRows(rowsOf);
      } catch (e) {
        thrown = e;
      }
      expect('$thrown', contains('did not advance'),
          reason: 'THE gap: the same 1000 rows came back for every offset and '
              'the read asked again, without end (stopped by the fake at '
              '${_Server.pageCap} pages)');
      expect(server.asked['t'], hasLength(2),
          reason: 'stopped at the first repeat');
    });

    test(
        'readFirstPerKey: a server that repeats a full page is not read '
        'forever', () async {
      table(1500);
      server.ignoreOffset = true;
      Object? thrown;
      try {
        await readFirstPerKey(rowsOf,
            keyOf: (r) => r['k'] as String?, wanted: {'k0', 'never'});
      } catch (e) {
        thrown = e;
      }
      expect('$thrown', contains('did not advance'));
      expect(server.asked['t'], hasLength(2));
    });

    // M23 review C08H P1-1: rows identical in the selected columns are not a
    // repeated page. Real reads select no `id` (sets of 20 kg x 10, a list of
    // exercise names); they must read to the end.
    PostgrestTransformBuilder<PostgrestList> keyless() =>
        Supabase.instance.client
            .from('t')
            .select('k')
            .order('id', ascending: true);

    test('readAllRows: identical rows without their id are read to the end',
        () async {
      table(2500);
      final rows = await readAllRows(keyless);
      expect(rows, hasLength(2500));
      expect(rows.first.keys, ['k'], reason: 'premise: only k is returned');
      expect(server.asked['t'], hasLength(3));
    });

    test(
        'readFirstPerKey: identical rows without their id are read to the '
        'end', () async {
      table(2500);
      final first = await readFirstPerKey(keyless,
          keyOf: (r) => r['k'] as String?, wanted: {'k0', 'never'});
      expect(first.keys, ['k0']);
      expect(server.asked['t'], hasLength(3));
    });

    test('control: a full page that differs from the last is read on',
        () async {
      table(3000, keys: 3);
      final first = await readFirstPerKey(rowsOf,
          keyOf: (r) => r['k'] as String?, wanted: {'k0', 'k1', 'k2', 'never'});
      expect(first.keys.toSet(), {'k0', 'k1', 'k2'});
      expect(server.asked['t'], hasLength(4),
          reason: 'three full pages, then the short (empty) one');
    });
  });
}
