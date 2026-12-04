import 'dart:convert';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/library_merge.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/exercise_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// OD-34 foundation (migration 227). Records, the logged-exercise list and
// progress grouped sets BY NAME: "Push Up" and "Push-Up" -- the same library
// exercise -- were two records and two progress lines. From 227 a set carries
// `library_exercise_id`; the app groups by it where present, joins a legacy
// unkeyed set to the key its exact name is logged under, and never counts a
// set twice. Against a database without the column it reads as before.

const _uid = '00000000-0000-4000-8000-0000000000e2';
const _k = '0b9fdac0-6df1-47b9-a317-da109c15da28'; // the push-up library row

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

List<String> _inList(String v) {
  final body = v.substring(4, v.length - 1); // in.( ... )
  final out = <String>[];
  final re = RegExp(r'"((?:[^"\\]|\\.)*)"|([^,]+)');
  for (final m in re.allMatches(body)) {
    out.add(m.group(1) ?? m.group(2)!.trim());
  }
  return out;
}

/// PostgREST enough for these reads: eq / in / is.null on the columns used.
/// [oldDb] answers like a database before 227: selecting the key column is 42703.
class _Server extends http.BaseClient {
  bool oldDb = false;
  final logs = <Map<String, Object?>>[
    {'id': 1, 'user_id': _uid, 'exercise_name': 'Push-Up', 'library_exercise_id': _k, 'weight_kg': 100, 'reps': 5,
     'completed': true, 'logged_at': '2026-11-01T10:00:00+00:00'},
    {'id': 2, 'user_id': _uid, 'exercise_name': 'Push Up', 'library_exercise_id': _k, 'weight_kg': 110, 'reps': 5,
     'completed': true, 'logged_at': '2026-11-02T10:00:00+00:00'},
    {'id': 3, 'user_id': _uid, 'exercise_name': 'Push Up', 'library_exercise_id': null, 'weight_kg': 90, 'reps': 5,
     'completed': true, 'logged_at': '2026-10-01T10:00:00+00:00'},
    {'id': 4, 'user_id': _uid, 'exercise_name': 'Zq Twin', 'library_exercise_id': null, 'weight_kg': 50, 'reps': 5,
     'completed': true, 'logged_at': '2026-11-03T10:00:00+00:00'},
    {'id': 5, 'user_id': _uid, 'exercise_name': 'Bench Press', 'library_exercise_id': null, 'weight_kg': 60, 'reps': 5,
     'completed': true, 'logged_at': '2026-11-04T10:00:00+00:00'},
  ];
  final exercises = <Map<String, Object?>>[
    {'id': _k, 'name': 'Push-Up', 'supports_rpe_tracking': false, 'supports_pr_tracking': false},
    {'id': 'aaaaaaaa-0000-4000-8000-000000000001', 'name': 'Plank',
     'supports_rpe_tracking': true, 'supports_pr_tracking': true},
  ];
  final selects = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    final table = request.url.pathSegments.last;
    final select = q['select'] ?? '';
    selects.add('$table?$select');
    http.StreamedResponse json(Object body, [int status = 200]) => http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))), status,
        request: request, headers: {'content-type': 'application/json'});
    if (oldDb && select.contains('library_exercise_id')) {
      return json({
        'code': '42703', 'details': null, 'hint': null,
        'message': 'column workout_set_logs.library_exercise_id does not exist',
      }, 400);
    }
    var out = table == 'custom_exercises' ? exercises : logs;
    q.forEach((col, v) {
      if (col == 'select' || col == 'order' || col == 'limit' || col == 'offset') return;
      if (v.startsWith('eq.')) {
        final want = v.substring(3);
        out = [for (final r in out) if ('${r[col]}' == want) r];
      } else if (v.startsWith('in.(')) {
        final want = _inList(v).toSet();
        out = [for (final r in out) if (want.contains('${r[col]}')) r];
      } else if (v == 'is.null') {
        out = [for (final r in out) if (r[col] == null) r];
      } else if (v.startsWith('gt.')) {
        out = [for (final r in out) if ((r[col] as num) > num.parse(v.substring(3))) r];
      }
    });
    if (oldDb) {
      out = [for (final r in out) Map.of(r)..remove('library_exercise_id')];
    }
    return json(out);
  }
}

final _server = _Server();

ExerciseDetail _d(String id, String name) => ExerciseDetail(
      id: id, name: name, category: 'Strength', muscleGroup: 'Chest',
      secondaryMuscles: const [], equipment: 'Bodyweight', difficulty: 'Beginner',
      description: '', instructions: const [], coachingCues: const [],
      commonMistakes: const [], alternatives: const [], tags: const [],
      videoVariants: const []);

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
  });
  setUp(() => _server.oldDb = false);

  test('one record per exercise: two spellings of one library row are one record', () async {
    final prs = await WorkoutService().getPersonalRecords();
    expect(prs.map((p) => '${p['exercise_name']}=${p['weight_kg']}'),
        ['Push Up=110.0', 'Bench Press=60.0', 'Zq Twin=50.0'],
        reason: 'THE defect: "Push-Up" 100 and "Push Up" 110 were two records');
    expect(prs.first['library_exercise_id'], _k);
  });

  test('a coach sees the client\'s records grouped the same way', () async {
    final prs = await WorkoutService().getClientPersonalRecords(_uid);
    expect(prs.length, 3);
  });

  test('the logged-exercise list names each exercise once', () async {
    expect(await WorkoutService().getLoggedExerciseNames(),
        ['Bench Press', 'Push Up', 'Zq Twin']);
  });

  test('progress for "Push-Up" includes its other spelling and its legacy sets', () async {
    final points = await WorkoutService().getExerciseProgression('Push-Up');
    expect(points.map((p) => p['max_weight']), [90.0, 100.0, 110.0]);
  });

  test('a database without migration 227 reads exactly as before (by name)', () async {
    _server.oldDb = true;
    final prs = await WorkoutService().getPersonalRecords();
    expect(prs.map((p) => p['exercise_name']).toSet(),
        {'Push Up', 'Push-Up', 'Bench Press', 'Zq Twin'});
    expect(await WorkoutService().getLoggedExerciseNames(),
        ['Bench Press', 'Push Up', 'Push-Up', 'Zq Twin']);
    final points = await WorkoutService().getExerciseProgression('Push-Up');
    expect(points.map((p) => p['max_weight']), [100.0]);
  });

  test('the set tracker reads the flags of the prescribed library row first', () async {
    final byId = await CustomExerciseService().metaForName('Plank', libraryExerciseId: _k);
    expect(byId.rpe, isFalse, reason: 'the id names Push-Up, whose RPE flag is off');
    final noId = await CustomExerciseService().metaForName('Plank', libraryExerciseId: 'ch4');
    expect(noId.rpe, isTrue, reason: 'a non-library id falls back to the name');
  });

  group('grouping rule (exercise_identity.dart)', () {
    test('an unkeyed name logged under two keys stays its own group', () {
      final g = exerciseGroupKeys([
        {'exercise_name': 'Twin', 'library_exercise_id': 'a'},
        {'exercise_name': 'Twin', 'library_exercise_id': 'b'},
        {'exercise_name': 'Twin'},
      ]);
      expect(g, ['key:a', 'key:b', 'name:Twin']);
    });
    test('rows with no key group by exact name, as before 227', () {
      expect(exerciseGroupKeys([
        {'exercise_name': 'Squat'}, {'exercise_name': 'squat'}, {'exercise_name': 'Squat'},
      ]), ['name:Squat', 'name:squat', 'name:Squat']);
    });
    test('library ids are uuids; bundled and instance ids are not', () {
      expect(isLibraryId(_k), isTrue);
      expect(isLibraryId('ch1'), isFalse);
      expect(isLibraryId('ex-push-up-0'), isFalse);
      expect(isLibraryId(null), isFalse);
    });
  });

  group('built-in duplicates (OD-34 variant, library_merge.dart)', () {
    final builtIn = [_d('ch4', 'Push-Up'), _d('cr3', 'Ab Wheel Rollout')];
    final library = [_d(_k, 'Push-Up'), _d('aaaaaaaa-0000-4000-8000-000000000001', 'Plank')];
    final ids = {'ch4', 'cr3'};
    List<String> names(List<ExerciseDetail> l) => [for (final e in l) '${e.id}:${e.name}'];

    test('the default keeps today\'s behaviour: both twins listed', () {
      expect(kBuiltInDuplicatePolicy, BuiltInDuplicatePolicy.showBoth);
      expect(names(mergeExerciseLists(first: builtIn, second: library, builtInIds: ids)).length, 4);
    });
    test('preferLibrary hides only the built-in twin', () {
      expect(names(mergeExerciseLists(first: builtIn, second: library, builtInIds: ids,
              policy: BuiltInDuplicatePolicy.preferLibrary)),
          ['cr3:Ab Wheel Rollout', '$_k:Push-Up', 'aaaaaaaa-0000-4000-8000-000000000001:Plank']);
    });
    test('preferBuiltIn hides only the library twin', () {
      expect(names(mergeExerciseLists(first: library, second: builtIn, builtInIds: ids,
              policy: BuiltInDuplicatePolicy.preferBuiltIn)),
          ['aaaaaaaa-0000-4000-8000-000000000001:Plank', 'ch4:Push-Up', 'cr3:Ab Wheel Rollout']);
    });
    test('the same id listed twice is listed once, under every policy', () {
      for (final p in BuiltInDuplicatePolicy.values) {
        expect(mergeExerciseLists(first: library, second: library, builtInIds: ids, policy: p).length, 2);
      }
    });
  });
}
