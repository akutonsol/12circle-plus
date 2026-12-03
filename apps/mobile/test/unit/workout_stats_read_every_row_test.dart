import 'dart:convert';

import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// C-APP-04 · Stats over a member's whole history stopped at 1000 rows.
//
// PostgREST answers at most `max_rows` rows to one request -- 1000 on Supabase
// (config.toml sets no other) -- and says nothing when it cuts a list short.
// Personal records, total volume, the logged-exercise list, the workout total
// and the client PRs a coach sees all read EVERY matching row in one request,
// unordered: once a member had logged ~1000 confirmed sets (40 workouts of 25
// sets) their records were computed from an arbitrary 1000 of them. A PR set
// later than that -- or an exercise only ever done after it -- vanished.
//
// C-APP-05 · The workout streak read the newest 30 `workout_logs` rows, so it
// could never be more than 30 days (fewer with two sessions a day).

const _uid = '00000000-0000-4000-8000-0000000000c4';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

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

/// A PostgREST with `max_rows = 1000`: `offset`/`limit` are honoured, and no
/// answer is longer than 1000 rows. Rows come back in the order stored.
class _Server extends http.BaseClient {
  final tables = <String, List<Map<String, Object?>>>{};
  final asked = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final table = request.url.pathSegments.last;
    final q = request.url.queryParameters;
    asked.add('$table ${request.url.query}');
    var rows = [
      for (final r in tables[table] ?? const <Map<String, Object?>>[])
        if (q['completed'] != 'eq.true' || r['completed'] == true) r
    ];
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? rows.length;
    rows = rows.skip(offset).take(limit).take(1000).toList();
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(rows))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

final _server = _Server();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
    // 1000 confirmed squat sets at 100 kg, then 499 bench sets at 80 kg and,
    // among them, the member's best squat: 150 kg.
    var n = 0;
    Map<String, Object?> set(String name, num kg) => {
          'id': 'set-${(n++).toString().padLeft(5, '0')}',
          'exercise_name': name, 'weight_kg': kg, 'reps': 5, 'completed': true,
          'logged_at': '2026-11-01T10:00:00+00:00',
        };
    _server.tables['workout_set_logs'] = [
      for (var i = 0; i < 1000; i++) set('Back Squat', 100),
      for (var i = 0; i < 499; i++) set('Bench Press', 80),
      set('Back Squat', 150),
    ];
    // 45 days in a row, through today, newest first.
    final now = DateTime.now();
    _server.tables['workout_logs'] = [
      for (var d = 0; d < 45; d++)
        {
          'id': 'log-$d',
          'completed_at':
              DateTime(now.year, now.month, now.day - d, 12).toUtc().toIso8601String(),
        },
    ];
  });

  test('C-APP-04 · a record set after the first 1000 rows is the record', () async {
    final prs = {
      for (final p in await WorkoutService().getPersonalRecords())
        p['exercise_name']: p['weight_kg']
    };
    expect(prs['Back Squat'], 150.0,
        reason: 'THE defect: the 150 kg squat was row 1500 of 1500');
    expect(prs['Bench Press'], 80.0,
        reason: 'an exercise only done after row 1000 has a record too');
  });

  test("C-APP-04 · a coach sees the client's records past the first 1000 rows",
      () async {
    final prs = await WorkoutService().getClientPersonalRecords('c1');
    expect(prs.map((p) => p['exercise_name']), contains('Bench Press'));
  });

  test('C-APP-04 · total volume counts every confirmed set', () async {
    // 1000 x 100 x 5 + 499 x 80 x 5 + 150 x 5
    expect(await WorkoutService().getTotalVolumeLifted(), 500000 + 199600 + 750);
  });

  test('C-APP-04 · the logged-exercise list names every exercise', () async {
    expect(await WorkoutService().getLoggedExerciseNames(),
        ['Back Squat', 'Bench Press']);
  });

  test('C-APP-05 · a 45-day streak reads 45, not 30', () async {
    expect(await WorkoutService().getCurrentStreak(), 45);
  });

  test('C-APP-05 · the workout total counts past one page', () async {
    final logs = _server.tables['workout_logs']!;
    _server.tables['workout_logs'] = [
      for (var i = 0; i < 1203; i++) {'id': 'w$i', 'completed_at': logs.first['completed_at']},
    ];
    addTearDown(() => _server.tables['workout_logs'] = logs);
    expect(await WorkoutService().getTotalWorkoutCount(), 1203);
  });

  test('the 30-day completion window is sent as a UTC instant', () async {
    _server.asked.clear();
    await WorkoutService().getCompletionRate();
    final q = Uri.splitQueryString(_server.asked.single.split(' ').skip(1).join(' '));
    final since = q['started_at']!.substring('gte.'.length);
    expect(since, endsWith('Z'),
        reason: 'a zoneless local time is read as UTC: the window moved by '
            "the member's offset");
  });
}
