import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/insights/domain/insights_provider.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/exercise_identity.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 25 · W1 · COMBINED-C-3 (REVIEW_M24_COMBINED C-3; REVIEW_I4_X3b N5),
// the workout and insights part · a non-finite value's record names its row.
//
// finiteNumberOrNull reports "<what> is not a finite number: <value>". The
// M22 convention for <what> is `table.column <row id>`, so the bad row can be
// found. These sites did not follow it:
//   * workout_service getExerciseProgression and getTotalVolumeLifted, and
//     exercise_identity personalRecordsByIdentity (own and a client's
//     records): `workout_set_logs.weight_kg`, no id — though every one of
//     those reads already selects `id`;
//   * insights_provider: `weekly_checkins.weight_kg`, no id; and its read did
//     not select `id`, so checkin_columns' labels read
//     `weekly_checkins.sleep_hours null` (energy is an int column: always
//     readable).
// The weight_logs labels (progress_screen, client_detail_screen) are other
// batches' (W2, W3) and are not tested here.
//
// The fake answers a read as PostgREST does: only the columns the request
// selects (`_Projecting` below). A column the app does not ask for is not in
// the row it gets back, which is how the insights label came to read "null".
// MOCKED (fake PostgREST; the real services and provider).
// HOW TO SEE IT FAIL: insights_provider.dart, workout_service.dart and
// exercise_identity.dart from mission25/impl/W1/before/.

const _uid = '00000000-0000-4000-8000-0000000025c3';
const _client = '00000000-0000-4000-8000-0000000025c4';

/// [row] as PostgREST answers `select=[select]`: only the columns named.
/// `*`, an absent select or an embed (not used by these reads) is the row.
Map<String, Object?> project(Map<String, Object?> row, String? select) {
  if (select == null || select == '*' || select.contains('(')) return row;
  final cols = select.split(',').map((c) => c.trim()).toSet();
  return {
    for (final e in row.entries)
      if (cols.contains(e.key)) e.key: e.value,
  };
}

/// [ProfileReadPostgrest] whose table reads are answered with the selected
/// columns only, as the real server answers them. Writes and the profile read
/// are unchanged. The GETs' `select` values are kept in [selects].
class _Projecting extends ProfileReadPostgrest {
  _Projecting(super.uid);

  final selects = <String, List<String?>>{};

  @override
  void reset() {
    super.reset();
    selects.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await super.send(request);
    if (request.method != 'GET' || !request.url.path.contains('/rest/v1/')) {
      return res;
    }
    final table = request.url.path.split('/').last;
    final select = request.url.queryParameters['select'];
    selects.putIfAbsent(table, () => []).add(select);
    final body = jsonDecode(await res.stream.bytesToString());
    Object? out = body;
    if (body is Map) {
      out = project(body.cast<String, Object?>(), select);
    } else if (body is List) {
      out = [
        for (final r in body)
          r is Map ? project(r.cast<String, Object?>(), select) : r,
      ];
    }
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(out))), res.statusCode,
        request: request, headers: res.headers);
  }
}

void main() {
  late _Projecting server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Projecting(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> records() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') '${f.error}',
      ];

  test('premise: the fake answers only the columns a read selects', () {
    final row = {'id': 'r1', 'weight_kg': 'NaN', 'reps': 5};
    expect(project(row, 'weight_kg,reps'), {'weight_kg': 'NaN', 'reps': 5});
    expect(project(row, 'id,weight_kg'), {'id': 'r1', 'weight_kg': 'NaN'});
    expect(project(row, null), row);
  });

  group('insights (weekly_checkins)', () {
    Future<InsightsData> read() async {
      server.reads['daily_scores'] = <Object>[];
      server.reads['workout_logs'] = <Object>[];
      server.reads['weekly_checkins'] = {
        'id': 'wc-7',
        // energy_level / energy are int columns (001:34, 000): a stored
        // value is always readable. sleep_hours and weight_kg are numeric.
        'energy_level': 4,
        'energy': null,
        'sleep_hours': 'Infinity',
        'sleep_hours_avg': null,
        'stress_level': 2,
        'weight_kg': 'NaN',
        'created_at': '2026-03-08T12:00:00Z',
      };
      final c = ProviderContainer(overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
      ]);
      addTearDown(c.dispose);
      c.listen(insightsProvider, (_, __) {});
      return c.read(insightsProvider.future);
    }

    test('each unreadable value is recorded with the check-in it is in',
        () async {
      final d = await read();
      expect(d.energy, 4, reason: 'the rest of the check-in is kept');
      expect(d.sleepHours, isNull, reason: 'premise: Infinity is no sleep');
      expect(d.weightKg, isNull);
      expect(d.stress, 2, reason: 'the rest of the check-in is kept');
      final r = records()..sort();
      expect(
          r,
          [
            'Bad state: weekly_checkins.sleep_hours wc-7 is not a finite '
                'number: Infinity',
            'Bad state: weekly_checkins.weight_kg wc-7 is not a finite '
                'number: NaN',
          ],
          reason: 'one record per unreadable value, each naming the check-in. '
              'THE defect: "weekly_checkins.sleep_hours null" (the read did '
              'not select id) and "weekly_checkins.weight_kg" (no row at '
              'all)');
      expect(r.any((s) => s.contains(' null is not')), isFalse);
    });
  });

  group('workout_set_logs.weight_kg', () {
    test('strength progression', () async {
      server.reads['workout_set_logs'] = [
        {
          'id': 'p1',
          'exercise_name': 'Squat',
          'weight_kg': 'NaN',
          'reps': 5,
          'logged_at': '2026-03-02T12:00:00Z',
        },
        {
          'id': 'p2',
          'exercise_name': 'Squat',
          'weight_kg': 100.0,
          'reps': 3,
          'logged_at': '2026-03-02T12:30:00Z',
        },
      ];
      final g = await WorkoutService().getExerciseProgression('Squat');
      expect(g.single['max_weight'], 100.0, reason: 'premise: as in M24');
      expect(
          records(),
          [
            'Bad state: workout_set_logs.weight_kg p1 '
                'is not a finite number: NaN'
          ],
          reason: 'THE defect: the record named no row');
    });

    test('total volume', () async {
      server.reads['workout_set_logs'] = [
        {'id': 'v1', 'weight_kg': 'Infinity', 'reps': 5},
        {'id': 'v2', 'weight_kg': 100.0, 'reps': 3},
      ];
      expect(await WorkoutService().getTotalVolumeLifted(), 300.0,
          reason: 'premise: as in M24');
      expect(
          records(),
          [
            'Bad state: workout_set_logs.weight_kg v1 '
                'is not a finite number: Infinity'
          ],
          reason: 'THE defect: the record named no row');
    });

    List<Map<String, Object?>> prRows(Object squat) => [
          {'id': 's1', 'exercise_name': 'Squat', 'weight_kg': squat, 'reps': 5},
          {'id': 's2', 'exercise_name': 'Squat', 'weight_kg': 100.0, 'reps': 3},
        ];

    test("the member's own records", () async {
      server.reads['workout_set_logs'] = prRows('NaN');
      final prs = await WorkoutService().getPersonalRecords();
      expect(prs.single['weight_kg'], 100.0, reason: 'premise: as in M24');
      expect(
          records(),
          [
            'Bad state: workout_set_logs.weight_kg s1 '
                'is not a finite number: NaN'
          ],
          reason: 'THE defect: the record named no row');
    });

    test("a client's records, on the coach's side", () async {
      server.reads['workout_set_logs'] = prRows('Infinity');
      final prs = await WorkoutService().getClientPersonalRecords(_client);
      expect(prs.single['weight_kg'], 100.0, reason: 'premise: as in M24');
      expect(
          records(),
          [
            'Bad state: workout_set_logs.weight_kg s1 '
                'is not a finite number: Infinity'
          ],
          reason: 'THE defect: the record named no row');
    });

    test('personalRecordsByIdentity names the row it was given', () {
      personalRecordsByIdentity([
        {'id': 'x9', 'exercise_name': 'Row', 'weight_kg': 'NaN', 'reps': 8},
      ]);
      expect(records(), [
        'Bad state: workout_set_logs.weight_kg x9 '
            'is not a finite number: NaN'
      ]);
    });

    test('control: readable weights record nothing', () async {
      server.reads['workout_set_logs'] = prRows(120.0);
      final prs = await WorkoutService().getPersonalRecords();
      expect(prs.single['weight_kg'], 120.0);
      expect(reported, isEmpty);
    });
  });
}
