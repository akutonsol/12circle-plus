// Mission 24 · M23-NF-05 · five paged member reads in workout_service.dart
// selected no `id`, so the paging guard did not cover them.
//
// readAllRows (lib/core/utils/read_all_rows.dart, M22 C-08 / M23 C08H) stops
// a read whose next full page begins and ends with the same `id`s as the one
// before it: a server not honouring the requested range (a proxy or cache
// dropping `offset`) would otherwise be asked again without end, and the rows
// would grow without bound. It compares `id`s only, and only when the read
// selects them (M23 review C08H P1-1: projected rows without their key can be
// identical). These five selected no `id`, so a repeated page was never
// detected:
//   getLoggedExerciseNames   (exercise_name[, library_exercise_id])
//   getCurrentStreak         (completed_at)
//   getPersonalRecords       (exercise_name, weight_kg, reps[, key])
//   getTotalVolumeLifted     (weight_kg, reps)
//   getClientPersonalRecords (exercise_name, weight_kg, reps[, key])
// Each now selects `id` (the compliance reads' pattern, M23 C08H N1); all five
// already ordered by `id` last. Nothing a caller sees changes: every consumer
// builds its own values from the rows and never reads `id`.
//
// The fake projects `select` as PostgREST does and can ignore `offset`
// (m23_coach_paging_hardening_test.dart's harness, copied, plus `gt.`). Its
// own cap stops a read that would otherwise never end. MOCKED.
// HOW TO SEE IT FAIL: workout_service.dart before M24 W
// (cplus-run/mission24/impl/W/before/, logs/NF-05_before.log).

import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

const _maxRows = 1000;
const _member = '00000000-0000-4000-8000-0000000f0005';
const _client = '00000000-0000-4000-8000-0000000c1005';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _member,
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
          'id': _member,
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
/// limit, at most [_maxRows] rows per answer, and only the selected columns.
class _Server extends http.BaseClient {
  final tables = <String, List<Map<String, Object?>>>{};
  final asked = <String, List<Map<String, String>>>{};

  /// A server that answers every offset as if it were 0.
  bool ignoreOffset = false;

  /// The fake's own stop: no read may ask one table more than this.
  static const pageCap = 25;

  void clear() {
    tables.clear();
    asked.clear();
    ignoreOffset = false;
  }

  static bool _match(Map<String, Object?> row, String col, String cond) {
    final v = row[col];
    String s(Object? o) => '$o';
    if (cond == 'is.null') return v == null;
    if (cond.startsWith('eq.')) return s(v) == cond.substring(3);
    if (cond.startsWith('gt.')) {
      return v is num && v > num.parse(cond.substring(3));
    }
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
    if (asked[table]!.length > pageCap) {
      throw StateError('fake: $table asked more than $pageCap times');
    }
    final offset = ignoreOffset ? 0 : int.tryParse(q['offset'] ?? '') ?? 0;
    var rows = [...?tables[table]];
    for (final e in q.entries) {
      if (const {'select', 'order', 'offset', 'limit'}.contains(e.key)) {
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
    // Only the selected columns come back, as from PostgREST.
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
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(rows))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

final _now = DateTime.now();

/// [days] calendar days before today, at local noon (+[minute]), as a UTC
/// instant.
String _daysAgo(int days, [int minute = 0]) =>
    DateTime(_now.year, _now.month, _now.day - days, 12, minute)
        .toUtc()
        .toIso8601String();

String _id(String prefix, int n) => '$prefix-${n.toString().padLeft(6, '0')}';

/// [n] confirmed sets of [uid]: 20 kg x 10 of Squat (identical in every
/// selected column but `id`), with a 140 kg x 3 Bench Press at [benchAt] and
/// a Deadlift at [deadliftAt] -- both past the first page.
List<Map<String, Object?>> _sets(String uid, int n,
        {int benchAt = 2300, int deadliftAt = 2400}) =>
    [
      for (var i = 0; i < n; i++)
        {
          'id': _id('set', i),
          'user_id': uid,
          'completed': true,
          'exercise_name': i == benchAt
              ? 'Bench Press'
              : i == deadliftAt
                  ? 'Deadlift'
                  : 'Squat',
          'weight_kg': i == benchAt
              ? 140
              : i == deadliftAt
                  ? 100
                  : 20,
          'reps': i == benchAt ? 3 : 10,
          'logged_at': _daysAgo(1),
        },
    ];

/// Two workouts a day on each of the last [days] days, newest first.
List<Map<String, Object?>> _workouts(int days) => [
      for (var d = 0; d < days; d++)
        for (var k = 0; k < 2; k++)
          {
            'id': _id('log', d * 2 + k),
            'user_id': _member,
            'completed_at': _daysAgo(d, k),
          },
    ];

void main() {
  final server = _Server();
  late List<AppFailure> failures;
  final svc = WorkoutService();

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

  setUp(() {
    server.clear();
    failures = [];
    setFailureSink(failures.add);
  });

  tearDown(resetFailureSink);

  // The five reads, each with the table it pages and a fixture of more than
  // two pages.
  final reads = <String, (String, void Function(), Future<Object?> Function())>{
    'getLoggedExerciseNames': (
      'workout_set_logs',
      () => server.tables['workout_set_logs'] = _sets(_member, 2500),
      svc.getLoggedExerciseNames,
    ),
    'getCurrentStreak': (
      'workout_logs',
      () => server.tables['workout_logs'] = _workouts(1250),
      svc.getCurrentStreak,
    ),
    'getPersonalRecords': (
      'workout_set_logs',
      () => server.tables['workout_set_logs'] = _sets(_member, 2500),
      svc.getPersonalRecords,
    ),
    'getTotalVolumeLifted': (
      'workout_set_logs',
      () => server.tables['workout_set_logs'] = _sets(_member, 2500),
      svc.getTotalVolumeLifted,
    ),
    'getClientPersonalRecords': (
      'workout_set_logs',
      () => server.tables['workout_set_logs'] = _sets(_client, 2500),
      () => svc.getClientPersonalRecords(_client),
    ),
  };

  group('M23-NF-05 · a server that repeats the same full page', () {
    for (final MapEntry(key: name, value: (table, seed, read))
        in reads.entries) {
      test('$name: stops at the first repeat, nothing double-counted',
          () async {
        seed();
        server.ignoreOffset = true;
        Object? thrown;
        Object? result;
        try {
          result = await read();
        } catch (e) {
          thrown = e;
        }
        expect(result, isNull,
            reason: 'no answer is made from a page read twice');
        expect(server.asked[table], hasLength(2),
            reason: 'THE defect: the repeat was never detected and the read '
                'asked again and again (here until the fake\'s own cap, '
                '${_Server.pageCap})');
        expect(
            thrown,
            isA<StateError>()
                .having((e) => '$e', 'message', contains('did not advance')),
            reason: "read_all_rows' guard, not the fake's cap");
      });
    }
  });

  group('M23-NF-05 · every request of the five selects `id`, ordered by it',
      () {
    for (final MapEntry(key: name, value: (table, seed, read))
        in reads.entries) {
      test('$name: `id` selected, `id` the last order key', () async {
        seed();
        await read();
        final asks = server.asked[table]!;
        expect(asks, hasLength(3), reason: 'premise: 2500 rows, 3 pages');
        for (final q in asks) {
          final cols = q['select']!.split(',').map((c) => c.trim());
          expect(cols, contains('id'),
              reason: 'THE defect: without `id` the guard cannot see a '
                  'repeated page');
          // e.g. `logged_at.asc.nullslast,id.asc.nullslast`
          expect(q['order']!.split(',').last, startsWith('id.'),
              reason: 'the stable tie-break the guard relies on');
        }
      });
    }
  });

  // Controls: a correct server, more than two pages. The answers are those of
  // every row read once -- including 2500 sets identical in every selected
  // column but `id`, which must not look like a repeat (M23 C08H P1-1).
  group('M23-NF-05 · a correct server, three pages: read whole, once', () {
    test('getTotalVolumeLifted: every set counted once', () async {
      server.tables['workout_set_logs'] = _sets(_member, 2500);
      expect(await svc.getTotalVolumeLifted(),
          2498 * 20 * 10 + 140 * 3 + 100 * 10);
      expect(server.asked['workout_set_logs'], hasLength(3));
    });

    test('getCurrentStreak: 1250 days, two workouts a day', () async {
      server.tables['workout_logs'] = _workouts(1250);
      expect(await svc.getCurrentStreak(), 1250);
      expect(server.asked['workout_logs'], hasLength(3));
    });

    test('getLoggedExerciseNames: the names past the first page', () async {
      server.tables['workout_set_logs'] = _sets(_member, 2500);
      expect(await svc.getLoggedExerciseNames(),
          ['Bench Press', 'Deadlift', 'Squat']);
    });

    test('getPersonalRecords: the record past the first page', () async {
      server.tables['workout_set_logs'] = _sets(_member, 2500);
      final prs = await svc.getPersonalRecords();
      expect(prs.map((p) => '${p['exercise_name']}=${p['weight_kg']}'),
          ['Bench Press=140.0', 'Deadlift=100.0', 'Squat=20.0']);
      expect(prs.every((p) => !p.containsKey('id')), isTrue,
          reason: 'what callers get is unchanged: no `id` key');
    });

    test("getClientPersonalRecords: the client's record past the first page",
        () async {
      server.tables['workout_set_logs'] = _sets(_client, 2500);
      final prs = await svc.getClientPersonalRecords(_client);
      expect(prs.map((p) => '${p['exercise_name']}=${p['weight_kg']}'),
          ['Bench Press=140.0', 'Deadlift=100.0', 'Squat=20.0']);
      expect(prs.every((p) => !p.containsKey('id')), isTrue);
    });

    test('nothing recorded as a failure on a correct server', () async {
      server.tables['workout_set_logs'] = _sets(_member, 2500);
      server.tables['workout_logs'] = _workouts(1250);
      for (final (_, _, read) in reads.values) {
        await read();
      }
      expect(failures, isEmpty);
    });
  });
}
