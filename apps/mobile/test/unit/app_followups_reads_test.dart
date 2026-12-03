import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/scoring/data/score_engine.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Core follow-ups 2026-12-03 -- four reads that came back in the wrong order,
// unbounded, or not at all:
//   N8  the badge shelf: a bare `.order('sort_order')` is DESCENDING in
//       postgrest-dart (unlike the JS client), so badges listed last-to-first;
//   N6  the coach roster's program name came from whichever ACTIVE assignment
//       the server returned last, not the newest;
//   N11 getExerciseBySlug used maybeSingle() on a slug that is unique per author
//       only, so a private copy sharing a global exercise's slug made it throw;
//   N9  the coach's live notifications read every notice the coach ever had.

const _uid = '00000000-0000-4000-8000-0000000f0110';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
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

/// Answers like PostgREST for the reads under test: `eq.` / `in.(...)`
/// filters, the feed cursor's `or=(created_at.lt.X,and(created_at.eq.X,id.lt.Y))`,
/// multi-column `order=`, `offset` / `limit`, the hosted project's 1000-row cap
/// per read (cut short silently, as max_rows does), and a single-object read
/// (`maybeSingle`) that matches several rows answered 406, as PostgREST does.
class _Server extends http.BaseClient {
  final tables = <String, List<Map<String, Object?>>>{};
  final requests = <Uri>[];
  static const maxRows = 1000;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request.url);
    final table = request.url.pathSegments.last;
    final q = request.url.queryParameters;
    var rows = [...?tables[table]];
    for (final e in q.entries) {
      final v = e.value;
      if (v.startsWith('eq.')) {
        rows = rows.where((r) => '${r[e.key]}' == v.substring(3)).toList();
      } else if (v.startsWith('in.(')) {
        final set = v.substring(4, v.length - 1).split(',').map((s) => s.replaceAll('"', '')).toSet();
        rows = rows.where((r) => set.contains('${r[e.key]}')).toList();
      }
    }
    final or = q['or'];
    if (or != null) {
      final m = RegExp(r'^\(created_at\.lt\.(.+?),and\(created_at\.eq\.(.+?),id\.lt\.(.+?)\)\)$').firstMatch(or);
      if (m == null) throw StateError('unexpected or=$or');
      final at = DateTime.parse(m.group(1)!);
      final id = m.group(3)!;
      rows = rows.where((r) {
        final c = DateTime.parse('${r['created_at']}');
        return c.isBefore(at) || (c.isAtSameMomentAs(at) && '${r['id']}'.compareTo(id) < 0);
      }).toList();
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
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? maxRows;
    rows = rows.skip(offset).take(limit < maxRows ? limit : maxRows).toList();
    final single = request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (single) {
      if (rows.length > 1) {
        return _json({'code': 'PGRST116', 'message': 'JSON object requested, multiple (or no) rows returned',
            'details': 'The result contains ${rows.length} rows', 'hint': null}, request, status: 406);
      }
      return _json(rows.isEmpty ? null : rows.single, request);
    }
    return _json(rows, request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r, {int status = 200}) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _server = _Server();

void _initSupabase() {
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
  });
}

void main() {
  _initSupabase();

  test('N8 the badges are listed in their sort order, first badge first', () async {
    _server.tables['badges'] = [
      {'id': 'b1', 'name': 'First Workout', 'sort_order': 1},
      {'id': 'b3', 'name': '30-Day Streak', 'sort_order': 3},
      {'id': 'b2', 'name': '7-Day Streak', 'sort_order': 2},
    ];
    final badges = await ScoreEngine().allBadges();
    expect(badges.map((b) => b['id']), ['b1', 'b2', 'b3'],
        reason: 'THE defect: a bare order() is descending in postgrest-dart');
  });

  test('N6 the roster names the client\'s NEWEST active program, whatever order rows arrive in', () async {
    _server.tables['coach_client_relationships'] = [
      {'coach_id': _uid, 'client_id': 'c1', 'status': 'active'},
    ];
    _server.tables['user_profiles'] = [
      {'id': 'c1', 'first_name': 'Ana', 'last_name': 'Ruiz', 'email': 'a@x', 'avatar_url': null,
       'role': 'client', 'risk_level': 'low', 'coaching_mode': 'coach_guided',
       'created_at': '2026-01-05T00:00:00+00:00'},
    ];
    // Stored newest first: a read that is not ordered and keeps the LAST row per
    // client names the older program.
    _server.tables['workout_program_assignments'] = [
      {'id': 'a2', 'client_id': 'c1', 'status': 'active', 'assigned_at': '2026-11-20T00:00:00+00:00',
       'workout_programs': {'name': 'Hypertrophy Block'}},
      {'id': 'a1', 'client_id': 'c1', 'status': 'active', 'assigned_at': '2026-09-01T00:00:00+00:00',
       'workout_programs': {'name': 'Strength Base'}},
    ];
    for (final stored in [
      [..._server.tables['workout_program_assignments']!],
      [..._server.tables['workout_program_assignments']!.reversed],
    ]) {
      _server.tables['workout_program_assignments'] = stored;
      final c = ProviderContainer(overrides: [
        currentUserProvider.overrideWithValue(Supabase.instance.client.auth.currentUser),
        tableTickerProvider.overrideWith((ref, table) => Stream.value(0)),
      ]);
      addTearDown(c.dispose);
      c.listen(coachClientsProvider, (_, __) {});
      for (var i = 0; i < 50 && !c.read(coachClientsProvider).hasValue; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final rows = c.read(coachClientsProvider).requireValue;
      expect(rows.single['program_name'], 'Hypertrophy Block',
          reason: 'THE defect: the program named was an arbitrary active assignment');
    }
  });

  group('N11 getExerciseBySlug with a slug shared by a private copy and a global exercise', () {
    setUp(() {
      _server.tables['custom_exercises'] = [
        {'id': 'g1', 'coach_id': 'someone-else', 'slug': 'goblet-squat', 'name': 'Goblet Squat',
         'visibility': 'global', 'created_at': '2026-03-01T00:00:00+00:00'},
        {'id': 'm1', 'coach_id': _uid, 'slug': 'goblet-squat', 'name': 'Goblet Squat (my cues)',
         'visibility': 'private', 'created_at': '2026-02-01T00:00:00+00:00'},
        {'id': 'o1', 'coach_id': 'third-coach', 'slug': 'goblet-squat', 'name': 'Goblet Squat (theirs)',
         'visibility': 'private', 'created_at': '2026-04-01T00:00:00+00:00'},
      ];
    });

    test("the caller's own copy is returned, without a throw", () async {
      final ex = await CustomExerciseService().getExerciseBySlug('goblet-squat');
      expect(ex?.id, 'm1', reason: 'THE defect: maybeSingle() threw on the shared slug');
    });

    test('without an own copy, the global exercise', () async {
      _server.tables['custom_exercises']!.removeWhere((r) => r['id'] == 'm1');
      final ex = await CustomExerciseService().getExerciseBySlug('goblet-squat');
      expect(ex?.id, 'g1');
    });

    test('no row is still null', () async {
      expect(await CustomExerciseService().getExerciseBySlug('no-such-slug'), isNull);
    });
  });

  test('N9 the coach notifications stream is bounded to the newest, newest first', () {
    final src = File('lib/features/dashboard/presentation/coach_dashboard_screen.dart').readAsStringSync();
    final start = src.indexOf('final coachNotificationsProvider');
    final body = src.substring(start, src.indexOf('});', start));
    final order = body.indexOf(".order('created_at', ascending: false)");
    final limit = body.indexOf('.limit(coachNotificationsShown)');
    expect(order, greaterThan(0), reason: 'newest first, the order the sheet shows');
    expect(limit, greaterThan(order),
        reason: 'THE defect: every notice the coach ever had was streamed, on open and on each reconnect');
    expect(coachNotificationsShown, inInclusiveRange(20, 200));
  });
}
