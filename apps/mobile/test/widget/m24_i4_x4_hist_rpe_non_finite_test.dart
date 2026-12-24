import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/workout_history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 4 · X4 · M24-NF-HIST-RPE (REVIEW_I4_NUMERIC NUM-06): a
// past session's sets in Workout History.
//
// `workout_set_logs.rpe` and `.weight_kg` are plain `numeric` (no CHECK), so
// a row written through the API can hold NaN or ±Infinity. PostgREST sends
// those as the JSON strings "NaN", "Infinity", "-Infinity" (no JSON number
// can be one); a weight of 1e400 is a JSON number that decodes to Infinity.
//  * RPE: the cell drew '$rpe', so the member read "NaN" / "Infinity".
//  * weight 1e400: Infinity passed `weight is num`, and formatLoad's
//    `(v * 10).round()` threw, so that session's sets failed to build.
// M24-NF-RPE fixed only the resume path (workout_service.dart). Here an
// unreadable value is read as missing — '—', the cells' existing text for a
// missing weight or RPE — and recorded once per read (finiteNumberOrNull),
// with the column and the row.
//
// Display of a readable value is unchanged: an RPE of 8 still reads "8" (not
// "8.0"), 7.5 reads "7.5", and loads go through formatLoad as before.
//
// MOCKED: a fake PostgREST answering the session's set rows (raw JSON, so a
// 1e400 can be sent). HOW TO SEE IT FAIL: workout_history_screen.dart from
// cplus-run/mission24/impl/I4_X4/before/ (logs/HIST-RPE_before.log).

const _uid = '00000000-0000-4000-8000-00000000a4a4';

/// The session's set rows, as raw JSON text (index = row).
var _rows = <String>[];

String _row(String id, int n, {String weight = '60', String rpe = 'null'}) =>
    '{"id":"$id","session_id":"s1","exercise_name":"Bench Press",'
    '"set_number":$n,"weight_kg":$weight,"reps":8,"rpe":$rpe,'
    '"completed":true,"logged_at":"2026-11-12T12:0$n:00+00:00"}';

class _Server extends http.BaseClient {
  int setReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final isSets = request.url.path.endsWith('/workout_set_logs');
    if (isSets) setReads++;
    final body = isSets ? '[${_rows.join(',')}]' : '[]';
    return http.StreamedResponse(Stream.value(utf8.encode(body)), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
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

final _server = _Server();

void main() {
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _server,
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });
  setUp(() {
    reported.clear();
    _server.setReads = 0;
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// Opens Upper Body A's sets for a member whose unit is [unit].
  Future<void> openSession(WidgetTester t, {String unit = 'metric'}) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
            id: _uid,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '2026-01-01T00:00:00Z')),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'unit_preference': unit}),
        workoutHistoryProvider.overrideWith((ref) async => [
              {
                'id': 's1',
                'workout_title': 'Upper Body A',
                'completed_at': '2026-11-12T12:00:00+00:00',
                'duration_seconds': 2700,
                'calories_burned': 320,
              },
            ]),
      ],
      child: const MaterialApp(home: WorkoutHistoryScreen()),
    ));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.tap(find.text('Upper Body A'));
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// The texts of set [n]'s row: SET, WEIGHT, REPS, RPE.
  List<String> rowOf(WidgetTester t, int n) {
    final setCell = find.text('$n');
    expect(setCell, findsOneWidget, reason: 'premise: set $n is shown');
    final row = find.ancestor(of: setCell, matching: find.byType(Row)).first;
    return [
      for (final w in t.widgetList<Text>(
          find.descendant(of: row, matching: find.byType(Text))))
        w.data ?? '',
    ];
  }

  List<String> nonFiniteRecords() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') '${f.error}',
      ];

  testWidgets(
      'an RPE stored as NaN / Infinity / -Infinity reads "—", not the word; '
      'each is recorded once, with its row', (t) async {
    _rows = [
      _row('l1', 1, rpe: '"NaN"'),
      _row('l2', 2, rpe: '"Infinity"'),
      _row('l3', 3, rpe: '"-Infinity"'),
    ];
    await openSession(t);
    expect(t.takeException(), isNull);
    expect(find.text('Bench Press'), findsOneWidget,
        reason: "premise: the session's sets are shown");
    for (final word in ['NaN', 'Infinity', '-Infinity']) {
      expect(find.text(word), findsNothing,
          reason: 'THE defect: the RPE cell drew "$word"');
    }
    expect(rowOf(t, 1), ['1', '60 kg', '8', '—']);
    expect(rowOf(t, 2), ['2', '60 kg', '8', '—']);
    expect(rowOf(t, 3), ['3', '60 kg', '8', '—']);
    expect(nonFiniteRecords(), [
      'Bad state: workout_set_logs.rpe l1 is not a finite number: NaN',
      'Bad state: workout_set_logs.rpe l2 is not a finite number: Infinity',
      'Bad state: workout_set_logs.rpe l3 is not a finite number: -Infinity',
    ]);
    // Collapse and open again: the read is not repeated, nor the record.
    await t.tap(find.text('Upper Body A'));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('Upper Body A'));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(rowOf(t, 1).last, '—');
    expect(_server.setReads, 1, reason: 'premise: the sets are read once');
    expect(nonFiniteRecords(), hasLength(3),
        reason: 'one record per unreadable value read, not per build');
    await close(t);
  });

  testWidgets(
      'a weight of 1e400 (Infinity) reads "—" and the sets still build; '
      'NaN / -Infinity weights too', (t) async {
    _rows = [
      _row('l1', 1, weight: '1e400', rpe: '8'),
      _row('l2', 2, weight: '"NaN"', rpe: '7.5'),
      _row('l3', 3, weight: '"-Infinity"'),
      _row('l4', 4, weight: '-1e400'),
    ];
    await openSession(t);
    expect(t.takeException(), isNull,
        reason: "THE defect: formatLoad's round() threw on Infinity");
    expect(find.text('Bench Press'), findsOneWidget,
        reason: "THE defect: the session's sets failed to build");
    expect(rowOf(t, 1), ['1', '—', '8', '8']);
    expect(rowOf(t, 2), ['2', '—', '8', '7.5']);
    expect(rowOf(t, 3), ['3', '—', '8', '—']);
    expect(rowOf(t, 4), ['4', '—', '8', '—']);
    expect(nonFiniteRecords(), [
      'Bad state: workout_set_logs.weight_kg l1 is not a finite number: '
          'Infinity',
      'Bad state: workout_set_logs.weight_kg l2 is not a finite number: NaN',
      'Bad state: workout_set_logs.weight_kg l3 is not a finite number: '
          '-Infinity',
      'Bad state: workout_set_logs.weight_kg l4 is not a finite number: '
          '-Infinity',
    ]);
    await close(t);
  });

  testWidgets(
      'control: readable values read exactly as before, and a missing one '
      'is "—" with nothing recorded', (t) async {
    _rows = [
      _row('l1', 1, weight: '${135 * kgPerLb}', rpe: '8'),
      _row('l2', 2, weight: '100', rpe: '7.5'),
      _row('l3', 3, weight: 'null', rpe: 'null'),
      _row('l4', 4, weight: '62.5', rpe: '"9"'),
    ];
    await openSession(t, unit: 'imperial');
    expect(t.takeException(), isNull);
    expect(rowOf(t, 1), ['1', '135 lb', '8', '8'],
        reason: 'an RPE of 8 is "8", not "8.0"');
    expect(rowOf(t, 2), ['2', '220.5 lb', '8', '7.5']);
    expect(rowOf(t, 3), ['3', '—', '8', '—']);
    expect(rowOf(t, 4), ['4', '137.8 lb', '8', '9'],
        reason: 'a finite RPE sent as a string reads as before');
    expect(nonFiniteRecords(), isEmpty);
    await close(t);
  });
}
