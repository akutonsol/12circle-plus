import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/insights/domain/insights_provider.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/exercise_identity.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/coach_client_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/train_hub_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · M23-NF-04 (M23 Item 2 review, F-6) · `weight_kg` read from
// tables other than user_profiles.
//
// M22-N1 read the profile's numbers through `finiteNumberOrNull`
// (core/utils/finite_number.dart). Other tables' `weight_kg` were still read
// with a bare `as num` / `as num?`. A `numeric` column can hold NaN (and, when
// it has no precision, ±Infinity), and PostgREST sends those as the JSON
// strings "NaN", "Infinity", "-Infinity"; the cast threw on them. Each read
// now goes through the same helper, and an unreadable weight is what a
// missing one is at that place:
//
//   surface                        site                          missing (null)
//   Body progress, Weight tab      progress_screen  (load)       a weigh-in without a weight is
//                                                                 left out, as WEEKLY AVG already
//                                                                 did (M15) — see note 1
//   coach client page, Progress    client_detail    (Total Change) left out of the
//                                                                 trend, then the site's
//                                                                 "fewer than two" rule
//                                                                 (M24 FX · N4-1; it was
//                                                                 `?? 0`: a 0 kg weigh-in)
//   Insights                       insights_provider             null
//   strength progression / volume  workout_service               `?? 0`, as before
//   personal records (Train hub,   exercise_identity             the set is skipped, as before
//     coach's client workout view)
//
// What the server can send (supabase/migrations, read only):
//   weight_logs.weight_kg       numeric(5,2) NOT NULL (000:168): "NaN" only. A
//                               column with a precision cannot hold ±Infinity,
//                               and null is refused. A finite value is a JSON
//                               number, never a string.
//   weekly_checkins.weight_kg   numeric (001:33): "NaN", "±Infinity", null.
//   workout_set_logs.weight_kg  numeric (001:165): "NaN", "±Infinity", null;
//                               the record reads filter `weight_kg > 0`, which
//                               in Postgres keeps NaN and +Infinity (NaN sorts
//                               above every number) and drops null/-Infinity.
// A case the server cannot send is a pin, not a fail-first; each says so.
//
// Note 1 · weight_logs.weight_kg is NOT NULL, so the Weight tab never had a
// rule for a missing weight: every site threw on null too. The one rule on
// that screen for a log without a numeric weight is WEEKLY AVG's (M15: such a
// log is not counted), and the screen's rule for an unknown measurement is
// its latest KNOWN value (M18 · NP-9). The load applies the first to every
// site of the tab: CURRENT WEIGHT is the latest readable weigh-in, the change
// is against the one before it, and the chart, the list and the count leave
// the unreadable one out.
//
// HOW TO SEE IT FAIL: the five lib files from mission24/impl/N4/before/.
// MOCKED (fake PostgREST, the real services and screens).

const _uid = '00000000-0000-4000-8000-0000000024a4';
const _clientId = '00000000-0000-4000-8000-0000000024c4';

/// (case, the value stored as PostgREST sends it).
const _cases = <(String, Object?)>[
  ('a string number', '72.5'),
  ('NaN', 'NaN'),
  ('Infinity', 'Infinity'),
  ('null', null),
  ('a normal value', 72.5),
];

bool _isBad(Object? v) =>
    v == 'NaN' || v == 'Infinity' || v == '-Infinity' || v == null;

/// A set's weight for case [v]: the normal case lifts 120 kg, so it beats the
/// 100 kg set beside it; the string case is "120".
Object? _set(Object? v) => v == 72.5 ? 120.0 : (v == '72.5' ? '120' : v);

/// What the screen must never draw for a stored non-finite value.
final _junk = RegExp(r'NaN|Infinity');

List<String> _texts(WidgetTester t) => [
      for (final w in t.widgetList<Text>(find.byType(Text)))
        w.data ?? w.textSpan?.toPlainText() ?? '',
    ];

bool _drawsJunk(WidgetTester t) => _texts(t).any(_junk.hasMatch);

/// The texts in the innermost Column around [label]: a card's label, figure
/// and unit.
List<String> _card(WidgetTester t, String label) {
  final col = find
      .ancestor(of: find.text(label).first, matching: find.byType(Column))
      .first;
  return [
    for (final w in t.widgetList<Text>(
        find.descendant(of: col, matching: find.byType(Text))))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ];
}

/// M24 · X4 · REVIEW_I3_JR2 F-4: [source] without its comments — `//` to the
/// end of the line (as before), and `/* … */` (nested, as Dart allows), whose
/// line breaks are kept. A call inside a block comment used to satisfy
/// [_bodyOf]'s callers. Strings are not parsed: a `/*` or `//` inside one
/// takes code away, which MOSTLY fails safe (a check that needs the call
/// fails). Not always: a `}` taken away (`'http://x'; }` on one line, or a
/// `'/*'` that runs to a later `*/`) unbalances [_bodyOf]'s brace count, and
/// the slice can run on past the body into a later member that does hold the
/// call (M25 · REVIEW_I4_X4 X4-R6).
String _withoutComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    if (source.startsWith('/*', i)) {
      var depth = 0;
      var j = i;
      while (j < source.length) {
        if (source.startsWith('/*', j)) {
          depth++;
          j += 2;
        } else if (source.startsWith('*/', j)) {
          depth--;
          j += 2;
          if (depth == 0) break;
        } else {
          if (source[j] == '\n') out.write('\n');
          j++;
        }
      }
      i = j;
    } else if (source.startsWith('//', i)) {
      final end = source.indexOf('\n', i);
      i = end < 0 ? source.length : end;
    } else {
      out.write(source[i]);
      i++;
    }
  }
  return out.toString();
}

/// M24 · I3_JR2 · REVIEW_I3_JR JR-3: the body of [name] in [source],
/// comments removed: from its declaration to the brace that closes it.
String _bodyOf(String source, String name) {
  final lines = const LineSplitter().convert(_withoutComments(source));
  final decl = RegExp('^\\s*Future<.*>\\s+$name\\(');
  final starts = [
    for (var i = 0; i < lines.length; i++)
      if (decl.hasMatch(lines[i])) i,
  ];
  expect(starts, hasLength(1), reason: 'premise: $name is declared once');
  var depth = 0;
  var opened = false;
  final body = StringBuffer();
  for (var i = starts.single; i < lines.length; i++) {
    for (final ch in lines[i].split('')) {
      if (ch == '{') {
        depth++;
        opened = true;
      } else if (ch == '}') {
        depth--;
      }
    }
    body.writeln(lines[i]);
    if (opened && depth == 0) return body.toString();
  }
  fail('$name: its body does not close');
}

void main() {
  late ProfileReadPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<AppFailure> reportsFor(String what) => [
        for (final f in reported)
          if ('${f.error}'.contains(what)) f,
      ];

  // ── 1. Body progress: the Weight tab ──────────────────────────────────────
  group('1 · Progress, Weight tab (weight_logs)', () {
    String ago(int days) => DateTime.now()
        .toUtc()
        .subtract(Duration(days: days, hours: 1))
        .toIso8601String();

    Future<void> open(WidgetTester t, Object? newest) async {
      server.profile = {'weight_kg': 90.0, 'weight_goal_kg': 70.0};
      // Newest first, as the screen asks for them.
      server.reads['weight_logs'] = [
        {'id': 'w3', 'weight_kg': newest, 'logged_at': ago(1)},
        {'id': 'w2', 'weight_kg': 79.5, 'logged_at': ago(2)},
        {'id': 'w1', 'weight_kg': 82.0, 'logged_at': ago(9)},
      ];
      await t.binding.setSurfaceSize(const Size(500, 4000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: ProgressScreen())));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    }

    for (final (name, v) in _cases) {
      final note = v == '72.5'
          ? ' (pin: PostgREST sends a numeric as a number)'
          : v == 'Infinity'
              ? ' (pin: numeric(5,2) cannot hold it)'
              : v == null
                  ? ' (pin: the column is NOT NULL)'
                  : '';
      testWidgets('the latest weigh-in is $name$note', (t) async {
        await open(t, v);
        expect(t.takeException(), isNull,
            reason: 'THE defect: the Weight tab threw on $name');
        expect(find.text('CURRENT WEIGHT'), findsOneWidget,
            reason: 'premise: the Weight tab is drawn');
        expect(_drawsJunk(t), isFalse);
        final texts = _texts(t);
        if (_isBad(v)) {
          // Left out, as a log without a numeric weight always was (M15).
          expect(_card(t, 'CURRENT WEIGHT'), contains('79.5'),
              reason: 'the latest readable weigh-in');
          expect(texts, contains('Last 2 Entries'));
          expect(texts, containsAll(['79.5 kg', '82.0 kg']));
          expect(
              texts.where(
                  (s) => s.endsWith(' kg') && s != '79.5 kg' && s != '82.0 kg'),
              isEmpty,
              reason: 'no history row for the unreadable weigh-in');
          expect(texts.any((s) => s.startsWith('-2.5 kg')), isTrue,
              reason: 'the change is against the weigh-in before it');
          expect(_card(t, 'WEEKLY AVG'), contains('79.5'));
          expect(reportsFor('weight_logs.weight_kg'),
              v == null ? isEmpty : hasLength(1),
              reason: 'reported once per load, with the column (a null is '
                  'not a bad value)');
        } else {
          // A finite weight is shown exactly as before.
          expect(_card(t, 'CURRENT WEIGHT'), contains('72.5'));
          expect(texts, contains('Last 3 Entries'));
          expect(texts, containsAll(['72.5 kg', '79.5 kg', '82.0 kg']));
          expect(texts.any((s) => s.startsWith('-7.0 kg')), isTrue);
          expect(_card(t, 'WEEKLY AVG'), contains('76.0'));
          expect(_card(t, 'REMAINING'), contains('2.5'));
          expect(reportsFor('weight_kg'), isEmpty,
              reason: 'nothing to report (this fake does not sign photos)');
        }
        await close(t);
      });
    }

    testWidgets('every weigh-in unreadable: the profile weight, as with none',
        (t) async {
      server.profile = {'weight_kg': 90.0, 'weight_goal_kg': 70.0};
      server.reads['weight_logs'] = [
        {'id': 'w1', 'weight_kg': 'NaN', 'logged_at': ago(1)},
      ];
      await t.binding.setSurfaceSize(const Size(500, 4000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: ProgressScreen())));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(t.takeException(), isNull);
      expect(_card(t, 'CURRENT WEIGHT'), contains('90.0'));
      expect(
          find.text('Log your first weight to see your chart'), findsOneWidget);
      expect(_drawsJunk(t), isFalse);
      await close(t);
    });
  });

  // ── 2. The coach's client page, Progress tab ──────────────────────────────
  group("2 · coach's client page, weight trend (weight_logs)", () {
    Future<List<String>> open(WidgetTester t, Object? latest,
        {List<Object?>? weights}) async {
      await t.binding.setSurfaceSize(const Size(600, 3200));
      addTearDown(() => t.binding.setSurfaceSize(null));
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
          clientDetailProvider(_clientId).overrideWith((ref) async => {
                'id': _clientId,
                'first_name': 'Jordan',
                'last_name': 'Test',
                'role': 'client',
                'weight_logs': weights == null
                    ? [
                        {
                          'weight_kg': latest,
                          'logged_at': '2026-03-08T12:00:00Z'
                        },
                        {
                          'weight_kg': 82.0,
                          'logged_at': '2026-03-01T12:00:00Z'
                        },
                      ]
                    : [
                        // Newest first, as clientDetailProvider reads them.
                        for (var i = 0; i < weights.length; i++)
                          {
                            'weight_kg': weights[i],
                            'logged_at': DateTime.utc(2026, 3, 8 - i, 12)
                                .toIso8601String(),
                          },
                      ],
              }),
          clientHasPaidPlanProvider(_clientId)
              .overrideWith((ref) async => true),
          clientScheduleProvider(_clientId).overrideWith((ref) async => null),
          clientScoreProvider(_clientId).overrideWith((ref) async => null),
        ],
        child: MaterialApp.router(routerConfig: router),
      ));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      await t.tap(find.text('Progress'));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      final texts = _texts(t);
      await t.pumpWidget(const SizedBox());
      return texts;
    }

    for (final (name, v) in _cases) {
      final note = v == '72.5'
          ? ' (pin: PostgREST sends a numeric as a number)'
          : v == 'Infinity'
              ? ' (pin: numeric(5,2) cannot hold it)'
              : v == null
                  ? ' (pin: the column is NOT NULL)'
                  : '';
      testWidgets('the latest weigh-in is $name$note', (t) async {
        final texts = await open(t, v);
        expect(t.takeException(), isNull,
            reason: 'THE defect: the Progress tab threw on $name');
        expect(texts, contains('WEIGHT TREND'),
            reason: 'premise: the weight trend is drawn');
        expect(texts.any(_junk.hasMatch), isFalse);
        if (_isBad(v)) {
          // The list row says it is unknown ("—"), as `_kg` always did.
          expect(texts, containsAll(['— kg', '82.0 kg']));
          // Total Change: exactly what this site does with a null weight,
          // whatever that is (since FX · N4-1: left out of the trend).
          final asNull = await open(t, null);
          expect(texts, asNull, reason: 'drawn exactly as a missing weight is');
          if (v != null) {
            expect(reportsFor('weight_logs.weight_kg'), isNotEmpty);
          }
        } else {
          expect(texts, containsAll(['82.0 kg', '-9.5 kg']),
              reason: 'Total Change as before (a string number is that '
                  'number)');
          // The list row (`_kg`) already drew anything but a num as "—" and
          // never threw; a string number is one only here, and cannot come.
          expect(texts, contains(v == 72.5 ? '72.5 kg' : '— kg'));
          expect(reported, isEmpty);
        }
      });
    }

    // M24 FX · REVIEW_N4 N4-1. An unreadable weigh-in made `?? 0` a 0 kg
    // weigh-in: "Total Change -82.0 kg · ↓ Losing" (or "+80.0 kg · ↑ Gaining")
    // from nothing. It is left out of the trend, as Body progress leaves it
    // out, and the site's own rule for fewer than two weigh-ins applies:
    // Direction "—" and no Total Change, exactly as with one weigh-in.
    String direction(List<String> texts) {
      expect(texts.where((s) => s == 'Direction'), hasLength(1),
          reason: 'premise: one Direction row');
      return texts[texts.indexOf('Direction') + 1];
    }

    testWidgets('reference: one weigh-in shows Direction "—", no Total Change',
        (t) async {
      final texts = await open(t, null, weights: [82.0]);
      expect(t.takeException(), isNull);
      expect(direction(texts), '—');
      expect(texts, isNot(contains('Total Change')));
    });

    for (final (name, weights, change, dir) in [
      ('THE defect: the latest of two is NaN', ['NaN', 82.0], null, '—'),
      ('THE defect: the earliest of two is NaN', [80.0, 'NaN'], null, '—'),
      (
        'THE defect: the latest of three is NaN (the next readable one counts)',
        ['NaN', 80.0, 82.0],
        '-2.0 kg',
        '↓ Losing'
      ),
      (
        'control: a NaN in the middle changes nothing',
        [80.0, 'NaN', 82.0],
        '-2.0 kg',
        '↓ Losing'
      ),
    ]) {
      testWidgets('N4-1 · $name', (t) async {
        final texts = await open(t, null, weights: weights);
        expect(t.takeException(), isNull);
        expect(texts, contains('WEIGHT TREND'), reason: 'premise');
        expect(texts.any(_junk.hasMatch), isFalse);
        expect(texts, isNot(contains('-82.0 kg')),
            reason: 'THE defect: the NaN read as a 0 kg weigh-in');
        expect(texts, isNot(contains('+80.0 kg')),
            reason: 'THE defect: the NaN read as a 0 kg weigh-in');
        expect(direction(texts), dir);
        if (change == null) {
          expect(texts, isNot(contains('Total Change')),
              reason: 'fewer than two readable weigh-ins: as with one');
        } else {
          expect(texts[texts.indexOf('Total Change') + 1], change);
        }
        // The list row still shows the weigh-in, as "—" (`_kg`).
        expect(texts, contains('— kg'));
        if (!name.startsWith('control')) {
          expect(reportsFor('weight_logs.weight_kg'), isNotEmpty);
        }
      });
    }
  });

  // ── 3. Insights ───────────────────────────────────────────────────────────
  group('3 · Insights (weekly_checkins)', () {
    for (final (name, v) in [..._cases, ('-Infinity', '-Infinity')]) {
      final note = v == '72.5' ? ' (pin: PostgREST sends a number)' : '';
      test('the latest check-in weight is $name$note', () async {
        server.reads['daily_scores'] = <Object>[];
        server.reads['workout_logs'] = <Object>[];
        server.reads['weekly_checkins'] = {
          'energy_level': 4,
          'stress_level': 2,
          'weight_kg': v,
          'created_at': '2026-03-08T12:00:00Z',
        };
        final c = ProviderContainer(overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
        ]);
        addTearDown(c.dispose);
        c.listen(insightsProvider, (_, __) {});
        final d = await c.read(insightsProvider.future);
        expect(d.energy, 4, reason: 'the rest of the check-in is kept');
        expect(d.stress, 2);
        if (_isBad(v)) {
          expect(d.weightKg, isNull,
              reason: 'THE defect: the read threw and Insights said "Could '
                  'not load insights."; now no weight, as a null');
          if (v != null) {
            expect(reportsFor('weekly_checkins.weight_kg'), hasLength(1));
          }
        } else {
          expect(d.weightKg, 72.5);
          expect(reported, isEmpty);
        }
      });
    }
  });

  // ── 4. Strength progression and total volume ──────────────────────────────
  group('4 · workout stats (workout_set_logs)', () {
    for (final (name, v) in [..._cases, ('-Infinity', '-Infinity')]) {
      final bad = _isBad(v);
      test('progression: a set of $name', () async {
        server.reads['workout_set_logs'] = [
          {
            'id': 'p1',
            'exercise_name': 'Squat',
            'weight_kg': _set(v),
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
        expect(g, hasLength(1), reason: 'one day');
        expect(g.single['sets_count'], 2, reason: 'counted, as a null set is');
        if (bad) {
          expect(g.single['max_weight'], 100.0,
              reason: 'THE defect: the read threw ("Couldn\'t load"); the '
                  'unreadable set weighs 0, as a null one');
          expect(g.single['total_volume'], 300.0);
          if (v != null) {
            expect(reportsFor('workout_set_logs.weight_kg'), isNotEmpty);
          }
        } else {
          expect(g.single['max_weight'], 120.0);
          expect(g.single['total_volume'], 900.0);
          expect(reportsFor('weight_kg'), isEmpty);
        }
      });

      test('total volume: a set of $name', () async {
        server.reads['workout_set_logs'] = [
          {'id': 'v1', 'weight_kg': _set(v), 'reps': 5},
          {'id': 'v2', 'weight_kg': 100.0, 'reps': 3},
        ];
        final total = await WorkoutService().getTotalVolumeLifted();
        expect(total, bad ? 300.0 : 900.0,
            reason: 'THE defect: the read threw; an unreadable weight is 0, '
                'as a null one');
        if (bad && v != null) {
          expect(reportsFor('workout_set_logs.weight_kg'), isNotEmpty);
        }
      });
    }
  });

  // ── 5. Personal records: identity, Train hub, the coach's view ────────────
  List<Map<String, Object?>> prRows(Object? squat) => [
        {'id': 's1', 'exercise_name': 'Squat', 'weight_kg': squat, 'reps': 5},
        {
          'id': 's2',
          'exercise_name': 'Bench Press',
          'weight_kg': 80.0,
          'reps': 5
        },
        {'id': 's3', 'exercise_name': 'Squat', 'weight_kg': 100.0, 'reps': 3},
      ];
  String noteFor(Object? v) => v == '72.5'
      ? ' (pin: PostgREST sends a number)'
      : v == null || v == '-Infinity'
          ? ' (pin: the read filters weight_kg > 0)'
          : '';

  group('5a · exercise identity: personalRecordsByIdentity', () {
    for (final (name, v) in [..._cases, ('-Infinity', '-Infinity')]) {
      test('a set of $name${noteFor(v)}', () {
        final prs = personalRecordsByIdentity(prRows(_set(v)));
        final squat = prs.firstWhere((p) => p['exercise_name'] == 'Squat');
        final bench =
            prs.firstWhere((p) => p['exercise_name'] == 'Bench Press');
        expect(bench['weight_kg'], 80.0, reason: 'the other record is kept');
        if (_isBad(v)) {
          expect(squat['weight_kg'], 100.0,
              reason: 'THE defect: the cast threw and every record was lost; '
                  'the unreadable set is skipped, as a null one');
          expect(squat['reps'], 3);
        } else {
          expect(squat['weight_kg'], 120.0);
          expect(squat['reps'], 5);
        }
        expect(prs.every((p) => (p['weight_kg'] as double).isFinite), isTrue);
      });
    }
  });

  test('5a · an exercise whose only set is unreadable has no record', () {
    final prs = personalRecordsByIdentity([
      {'id': 'd1', 'exercise_name': 'Deadlift', 'weight_kg': 'NaN', 'reps': 5},
      {
        'id': 'b1',
        'exercise_name': 'Bench Press',
        'weight_kg': 80.0,
        'reps': 5
      },
    ]);
    expect([for (final p in prs) p['exercise_name']], ['Bench Press'],
        reason: 'as a set with no weight: no record, not a 0 kg one');
  });

  group('5b · Train hub Personal Records', () {
    Future<void> open(WidgetTester t) async {
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(900, 6000);
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          currentUserProfileProvider
              .overrideWith((ref) async => {'role': 'client'}),
          currentStreakProvider.overrideWith((ref) async => 0),
          weeklyWorkoutCountProvider.overrideWith((ref) async => 0),
          totalWorkoutCountProvider.overrideWith((ref) async => 0),
          completionRateProvider.overrideWith((ref) async => 0),
          activeSessionProvider.overrideWith((ref) async => null),
          assignedWorkoutsProvider.overrideWith((ref) async => []),
        ],
        child: const MaterialApp(home: TrainHubScreen()),
      ));
      await t.pumpAndSettle();
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    }

    for (final (name, v) in _cases) {
      testWidgets('a set of $name${noteFor(v)}', (t) async {
        server.reads['workout_set_logs'] = prRows(_set(v));
        await open(t);
        expect(t.takeException(), isNull);
        expect(find.textContaining("Couldn't load"), findsNothing,
            reason: 'THE defect: one unreadable set failed the whole section');
        expect(find.text('Squat'), findsWidgets);
        expect(find.text('Bench Press'), findsWidgets);
        final squat = _isBad(v)
            ? '${formatLoad(100.0, metric: false)} × 3'
            : '${formatLoad(120.0, metric: false)} × 5';
        expect(find.text(squat), findsOneWidget,
            reason:
                _isBad(v) ? 'the set is skipped, as a null one' : 'as before');
        expect(find.text('${formatLoad(80.0, metric: false)} × 5'),
            findsOneWidget);
        expect(_drawsJunk(t), isFalse);
        await close(t);
      });
    }
  });

  group("5c · the coach's client workout view: records", () {
    Future<void> open(WidgetTester t) async {
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(900, 2400);
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          clientWorkoutStatsProvider(_uid).overrideWith((ref) async => [
                {'client_id': 'c1', 'client_name': 'Ana', 'total_completed': 3},
              ]),
          clientRecentSessionsProvider('c1').overrideWith((ref) async => []),
        ],
        child: const MaterialApp(home: CoachClientWorkoutScreen()),
      ));
      await t.pumpAndSettle();
      await t.tap(find.text('Ana'));
      await t.pumpAndSettle();
    }

    for (final (name, v) in _cases) {
      testWidgets('a set of $name${noteFor(v)}', (t) async {
        server.reads['workout_set_logs'] = prRows(_set(v));
        await open(t);
        expect(t.takeException(), isNull);
        expect(find.text("Couldn't load personal records"), findsNothing,
            reason: 'THE defect: one unreadable set failed the whole list');
        expect(find.text('Squat'), findsOneWidget);
        expect(find.text(_isBad(v) ? '100.0kg × 3' : '120.0kg × 5'),
            findsOneWidget);
        expect(find.text('80.0kg × 5'), findsOneWidget);
        expect(_drawsJunk(t), isFalse);
      });
    }
  });

  // ── Guard ─────────────────────────────────────────────────────────────────
  // A `weight_kg` value cast `as num` straight off a server row throws on
  // "NaN"/"Infinity". Read it through finiteNumberOrNull. The lines allowed
  // below read a value that is already a finite double.
  //
  // M24 FX · REVIEW_N4 N4-2: each allowance is (file, line, how many times),
  // so the same line in another file is not let through, and an allowance
  // whose line is gone fails here instead of lingering. Also caught: the
  // double-quoted key (["weight_kg"]), the contract constant (kWeightKg) and
  // `as double`. M24 · REVIEW_FX FX-2: also a postfix bang (`]! as num`), a
  // decimal default (`?? 0.0) as num`), `as int`, a dynamic `.toDouble()` /
  // `?.toDouble()` with no cast, and a cast the formatter broke onto the next
  // line (the whole file is scanned; a hit is reported on the line where the
  // read starts, once per line). M24 · I3_JR · M24-NF-R2: also the `'weight'`
  // alias a resumed set carries (`['weight'] as num?`), with the read it comes
  // from held to `finiteNumberOrNull` (the last check). A tripwire for these
  // forms only: a two-step read (`final v = r['weight_kg']; … v as num`),
  // another renamed key or `double.parse('${r['weight_kg']}')` (NaN, no
  // throw) is not seen.
  test('no file under lib/ casts a weight_kg read with a bare `as num`', () {
    const progress = 'lib/features/progress/presentation/progress_screen.dart';
    const identity = 'lib/features/workout/domain/exercise_identity.dart';
    const workoutZone =
        'lib/features/workout/presentation/active_workout_screen.dart';
    const allowed = <(String, String), int>{
      // progress_screen.dart: rows of `_weightLogs`, normalised at load.
      (
        progress,
        "return ((_weightLogs.first['weight_kg']) as num).toDouble();"
      ): 1,
      (progress, "final prev = (logs[1]['weight_kg'] as num).toDouble();"): 1,
      (
        progress,
        "weight: '\${(e.value['weight_kg'] as num).toStringAsFixed(1)} kg',"
      ): 1,
      (
        progress,
        "[for (final l in logs) (l['weight_kg'] as num).toDouble()], size);"
      ): 1,
      // progress_screen.dart weeklyAverageKg: `is num` on the line above.
      (progress, "(l['weight_kg'] as num).toDouble(),"): 1,
      // Train hub / coach view: records from personalRecordsByIdentity.
      (
        'lib/features/workout/presentation/train_hub_screen.dart',
        "final weight = (pr['weight_kg'] as num?)?.toDouble() ?? 0;"
      ): 1,
      (
        'lib/features/workout/presentation/coach_client_workout_screen.dart',
        "final weight = (pr['weight_kg'] as num?)?.toDouble() ?? 0;"
      ): 1,
      // exercise_identity.dart personalRecordsByIdentity: its own records,
      // whose weight_kg is the finite double it read the line before.
      (identity, "if (cur == null || w > (cur['weight_kg'] as double)) {"): 1,
      (
        identity,
        "..sort((a, b) => (b['weight_kg'] as double).compareTo(a['weight_kg'] as double));"
      ): 1,
      // user_profile_model.dart UserProfile.fromJson: no caller in lib/
      // (M23 N-1); the profile is read through finiteNumberOrNull (M22-N1).
      (
        'lib/features/profile/data/models/user_profile_model.dart',
        'weightKg: (json["weight_kg"] as num?)?.toDouble(),'
      ): 1,
      // active_workout_screen.dart (M24-NF-R2): a set's `'weight'` is what
      // getSessionCompletedSets read through finiteNumberOrNull (checked
      // below), or the member's own parsed input.
      (
        workoutZone,
        "(data['weight'] as num?)?.toDouble() ?? set.weightKg ?? 0,"
      ): 1,
      (workoutZone, "weightKg: (st['weight'] as num?)?.toDouble(),"): 1,
      (workoutZone, "savedWeightKg: (setData['weight'] as num?)?.toDouble(),"):
          1,
      (
        workoutZone,
        "final weightKg = (data['weight'] as num?)?.toDouble() ?? 0;"
      ): 1,
    };
    final cast =
        RegExp(r"""(weight_kg['"]|\[['"]weight['"]|kWeightKg)\]!?\)*\s*"""
            r"""(\?\?\s*[\d.]+\s*\))?\s*"""
            r"""(as\s+(num|double|int)\b|\??\.toDouble\(\))""");
    final offenders = <String>[];
    final seen = <(String, String), int>{};
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final path = f.path.replaceAll(r'\', '/');
      final text = f.readAsStringSync();
      final lines = const LineSplitter().convert(text);
      final hits = <int>{
        for (final m in cast.allMatches(text))
          '\n'.allMatches(text.substring(0, m.start)).length,
      }.toList()
        ..sort();
      for (final i in hits) {
        final key = (path, lines[i].trim());
        if (allowed.containsKey(key)) {
          seen[key] = (seen[key] ?? 0) + 1;
        } else {
          offenders.add('$path:${i + 1}');
        }
      }
    }
    expect(offenders, isEmpty,
        reason: 'read it through finiteNumberOrNull (M23-NF-04)');
    for (final MapEntry(:key, :value) in allowed.entries) {
      expect(seen[key] ?? 0, value,
          reason: 'allowed $key: the line is gone or repeated; '
              'update the allowance with what it reads now');
    }
    // M24-NF-R2: what lets the four Workout Zone lines through.
    // M24 · I3_JR2 · JR-3: held to getSessionCompletedSets' own code, `//`
    // comments removed, so a comment or another function no longer satisfies
    // it; and no read in lib/ passes a row's weight_kg on raw as `'weight'`.
    final service = _bodyOf(
            File('lib/features/workout/data/workout_service.dart')
                .readAsStringSync(),
            'getSessionCompletedSets')
        .replaceAll(RegExp(r'\s+'), '');
    expect(service.contains("'weight':finiteNumberOrNull(row['weight_kg'],"),
        isTrue,
        reason: "workout_service.dart getSessionCompletedSets: a resumed set's "
            'weight is read through finiteNumberOrNull (M24-NF-R2)');
    final raw = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final code = [
        for (final l in f.readAsLinesSync()) l.replaceFirst(RegExp('//.*'), '')
      ].join().replaceAll(RegExp(r'\s+'), '');
      if (code.contains("'weight':row['weight_kg']")) raw.add(f.path);
    }
    expect(raw, isEmpty,
        reason: "no other read passes a row's weight_kg on raw (M24-NF-R2)");
  });
}
