import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/data/workout_snapshot.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/set_tracker_row.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, signInAs;
import '../support/workout_members_server.dart';

// Mission 24 · Item 3 · batch JR2 · M24-NF-RPE (REVIEW_I3_JR JR-2) ·
// resuming a workout with a set whose stored RPE cannot be read as a number.
//
// `workout_set_logs.rpe` is `numeric` with no precision and no CHECK
// (001_full_ecosystem.sql:166), so it can hold NaN and ±Infinity; PostgREST
// sends them as the JSON strings "NaN", "Infinity", "-Infinity".
// `getSessionCompletedSets` passed the raw value on as the set's `'rpe'`
// (R-2 sanitised only `'weight'`), and the Workout Zone read it with a bare
// `as num?` / `as num`:
//   - the set row (`savedRpe`, active_workout_screen.dart:2141) threw in
//     build: the resumed set did not draw;
//   - `_persistFromState` (:978) threw on the next save of that set;
//   - `_editCompletedSet` (:2220) threw opening the correction dialog.
// The read now goes through `finiteNumberOrNull`, as the weight does, so an
// unreadable RPE is what a missing (null) one already is at every one of
// those sites (the row shows "—", the save sends no RPE, the dialog's field
// is blank), and it is reported with the column.
//
// THE CONSEQUENCE, stated and pinned (as R-2's for the weight): `rpe` is
// always written (workout_service.dart saveSetLog / _writeSetLog). So the
// next save of such a set (a note, or a correction) writes a null RPE over
// the stored unreadable value — exactly what it writes for a stored null.
// Before, that save threw and nothing was written (the stored value
// survived, the note was lost).
//
// What the server can send: NaN, ±Infinity and null (the column is nullable,
// with no precision). A finite number arrives as a JSON number; the string
// number case ("8.5") is a pin of `finiteNumberOrNull`'s rule (read as that
// number), not a fail-first claim about the server.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer). MOCKED.
// HOW TO SEE IT FAIL: workout_service.dart from
// cplus-run/mission24/impl/I3_JR2/before/.

final _workout = WorkoutService().getSampleWorkouts().first;
final _ex = _workout.exercises.first;
final _set1 = _ex.sets[0];
final _set2 = _ex.sets[1];

Map<String, Object?> _snap(Workout w) => Map<String, Object?>.from(
    jsonDecode(jsonEncode(workoutToSnapshot(w))) as Map);

/// (case, `rpe` as PostgREST sends it, what the set's RPE must read as).
const _cases = <(String, Object?, double?)>[
  ('NaN', 'NaN', null),
  ('Infinity', 'Infinity', null),
  ('-Infinity', '-Infinity', null),
  ('a string number (a pin)', '8.5', 8.5),
  ('null (the existing rule)', null, null),
  ('a normal value', 7.5, 7.5),
];

bool _unreadable(Object? v) =>
    v is String && double.tryParse(v)?.isFinite != true;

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

/// The body of [name] in [source], comments removed: from its declaration
/// to the brace that closes it.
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
  late WorkoutMembersServer server;
  late ProviderContainer c;
  late List<AppFailure> failures;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    failures = [];
    setFailureSink(failures.add);
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      memberPrefersMetricProvider.overrideWithValue(true),
    ]);
    c.listen(restoringUserIdProvider, (_, __) {});
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  List<AppFailure> rpeReports() => [
        for (final f in failures)
          if ('${f.error}'.contains('workout_set_logs.rpe')) f
      ];

  /// A's unfinished session of [_workout]: set 1 done, 8 × 72.5 kg at
  /// [rpe]; set 2 done, 8 × 100 kg at RPE 9.
  String seed(Object? rpe) {
    final row = server.seedSession(memberA,
        workoutId: _workout.id,
        title: _workout.title,
        snapshot: _snap(_workout));
    final sid = row['id'] as String;
    for (final (id, set, kg, r) in [
      ('log-1', _set1, 72.5, rpe),
      ('log-2', _set2, 100, 9)
    ]) {
      server.setLogs.add({
        'id': id,
        'session_id': sid,
        'user_id': memberA,
        'exercise_name': _ex.exercise.name,
        'exercise_instance_id': _ex.instanceId,
        'set_id': set.id,
        'set_number': set.setNumber,
        'reps': 8,
        'weight_kg': kg,
        'rpe': r,
        'completed': true,
      });
    }
    return sid;
  }

  Future<void> settle(WidgetTester t, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/active-workout', routes: [
      ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
        GoRoute(path: '/home', builder: (_, __) => const Text('home screen')),
        GoRoute(
            path: '/active-workout',
            builder: (_, __) => const ActiveWorkoutScreen()),
      ]),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// A resumes the session in the Zone; both sets are seated as done.
  Future<void> resume(WidgetTester t, Object? rpe) async {
    seed(rpe);
    c.read(selectedWorkoutProvider.notifier).state = _workout;
    await mount(t);
    expect(c.read(activeWorkoutProvider.notifier).completedSetCount, 2,
        reason: 'premise: both logged sets are seated');
  }

  Finder row(int i) => find.byType(SetTrackerRow).at(i);

  List<String> textsIn(WidgetTester t, Finder f) => [
        for (final w in t.widgetList<Text>(
            find.descendant(of: f, matching: find.byType(Text))))
          w.data ?? w.textSpan?.toPlainText() ?? '',
      ];

  /// Every write of set 1's row since [mark], as sent.
  List<Map<String, Object?>> set1Writes(int mark) => [
        for (final a in server.asked.skip(mark))
          if (a.table == 'workout_set_logs' &&
              a.method != 'GET' &&
              '${Uri.decodeQueryComponent(a.query)}${a.body}'
                  .contains(_set1.id))
            Map<String, Object?>.from(jsonDecode(a.body) as Map)
      ];

  String shown(double? want) => want == null
      ? '—'
      : want == want.roundToDouble()
          ? want.toStringAsFixed(0)
          : want.toStringAsFixed(1);

  group('M24-NF-RPE · the read: getSessionCompletedSets', () {
    for (final (name, stored, want) in _cases) {
      test('a stored RPE of $name', () async {
        final sid = seed(stored);
        final got = await WorkoutService().getSessionCompletedSets(sid);
        final set1 =
            got[_ex.instanceId]!.singleWhere((r) => r['set_id'] == _set1.id);
        expect(set1['rpe'], want,
            reason: 'an unreadable RPE is read as a missing one');
        final set2 =
            got[_ex.instanceId]!.singleWhere((r) => r['set_id'] == _set2.id);
        expect(set2['rpe'], 9);
        expect(rpeReports(), hasLength(_unreadable(stored) ? 1 : 0),
            reason: 'reported with its column when it cannot be read, '
                'and only then');
        if (_unreadable(stored)) {
          expect('${rpeReports().single.error}', contains('$stored'));
          expect('${rpeReports().single.error}', contains('log-1'));
        }
      });
    }
  });

  group('M24-NF-RPE · the cold-start restore (workout_restoration.dart)', () {
    for (final (name, stored, want) in _cases) {
      test('a stored RPE of $name', () async {
        seed(stored);
        final restored =
            await c.read(workoutSessionRestorerProvider).restore(memberA);
        expect(restored, isNotNull, reason: 'premise: the session restores');
        expect(restored!.setState[_set1.id]?['completed'], isTrue);
        expect(restored.setState[_set1.id]?['rpe'], want);
        expect(restored.setState[_set1.id]?['weight'], 72.5);
        expect(restored.setState[_set2.id]?['rpe'], 9);
      });
    }
  });

  group('M24-NF-RPE · the Zone: the resumed set draws', () {
    for (final (name, stored, want) in _cases) {
      testWidgets('a stored RPE of $name: the set draws with its RPE',
          (t) async {
        await resume(t, stored);
        expect(row(0), findsOneWidget,
            reason: 'THE defect: the resumed set threw in build (:2141)');
        expect(t.widget<SetTrackerRow>(row(0)).showRpe, isTrue,
            reason: 'premise: the RPE column is shown');
        // A done set shows its recorded RPE; a missing one is "—".
        expect(textsIn(t, row(0)), containsAll([shown(want), '72.5', '8']));
        expect(t.widget<SetTrackerRow>(row(0)).savedRpe, want);
        expect(textsIn(t, row(1)), containsAll(['9', '100']));
        await close(t);
      });
    }
  });

  group('M24-NF-RPE · the next save of that set (the stated consequence)', () {
    for (final (name, stored, want) in _cases) {
      testWidgets(
          'a stored RPE of $name: a note on the resumed set writes '
          '${want == null ? 'no RPE (null), as for a stored null' : 'its RPE back ($want)'}',
          (t) async {
        await resume(t, stored);
        final mark = server.asked.length;
        await t.tap(find.descendant(
            of: row(0), matching: find.byIcon(Icons.notes_outlined)));
        await settle(t, 5);
        await t.enterText(
            find.descendant(
                of: row(0),
                matching: find.widgetWithText(TextField, 'Add set note...')),
            'felt heavy');
        await t.pump(const Duration(milliseconds: 700)); // the row's debounce
        await settle(t, 5);
        final writes = set1Writes(mark);
        expect(writes, isNotEmpty,
            reason: 'THE defect: the save threw (:978); premise: the note '
                'was saved');
        for (final w in writes) {
          expect(w.containsKey('rpe'), isTrue, reason: 'rpe is always sent');
          expect(w['rpe'], want,
              reason: 'exactly what is written: the stored RPE when it '
                  'reads, else none (as for a stored null)');
          expect(w['weight_kg'], 72.5);
          expect(w['completed'], isTrue);
          expect(w['notes'], 'felt heavy');
        }
        final stored1 =
            server.setLogs.singleWhere((r) => r['set_id'] == _set1.id);
        expect(stored1['rpe'], want);
        await close(t);
      });
    }
  });

  group('M24-NF-RPE · the correction dialog of that set', () {
    for (final (name, stored, want) in _cases) {
      testWidgets(
          'a stored RPE of $name: the dialog opens with '
          '${want == null ? 'a blank RPE' : 'its RPE'}, and a reps '
          'correction writes ${want == null ? 'no RPE' : 'it back'}',
          (t) async {
        await resume(t, stored);
        await t.tap(find.descendant(
            of: row(0), matching: find.text('Adjust weight or reps')));
        await settle(t, 5);
        final dialog = find.byType(AlertDialog);
        expect(dialog, findsOneWidget,
            reason: 'THE defect: opening the correction threw (:2220)');
        final fields =
            find.descendant(of: dialog, matching: find.byType(TextField));
        expect(fields, findsNWidgets(3),
            reason: 'premise: weight, reps and RPE');
        final rpeText = t.widget<TextField>(fields.at(2)).controller!.text;
        expect(rpeText, want == null ? '' : shown(want));
        expect(t.widget<TextField>(fields.at(0)).controller!.text, '72.5');

        final mark = server.asked.length;
        await t.enterText(fields.at(1), '9');
        await t.pump();
        await t.tap(find.text('Save Correction'));
        await settle(t, 5);
        final writes = set1Writes(mark);
        expect(writes, isNotEmpty, reason: 'premise: the correction saved');
        for (final w in writes) {
          expect(w['reps'], 9);
          expect(w['rpe'], want,
              reason: 'a blank RPE field is no RPE, as for a stored null');
          expect(w['weight_kg'], 72.5);
          expect(w['completed'], isTrue);
        }
        await close(t);
      });
    }
  });

  // ── Guard ─────────────────────────────────────────────────────────────────
  // An `rpe` value cast `as num` straight off a server row throws on
  // "NaN"/"Infinity". The three Workout Zone readers below read a resumed
  // set's `'rpe'`, which getSessionCompletedSets reads through
  // finiteNumberOrNull (held by the second test), or the member's own parsed
  // input. The same forms as the m24_nf04 guard's (postfix bang, a default,
  // `as num|double|int`, a dynamic `.toDouble()`, a cast broken onto the next
  // line). A tripwire for these forms only: a two-step read or another
  // renamed key is not seen.
  test('no file under lib/ casts an rpe read with a bare `as num`', () {
    const workoutZone =
        'lib/features/workout/presentation/active_workout_screen.dart';
    const allowed = <(String, String), int>{
      (workoutZone, "(data['rpe'] as num?)?.toDouble(),"): 1,
      (workoutZone, "savedRpe: (setData['rpe'] as num?)?.toDouble(),"): 1,
      (
        workoutZone,
        "text: data['rpe'] != null ? _fmtNum((data['rpe'] as num).toDouble()) : '');"
      ): 1,
    };
    final cast = RegExp(r"""\[['"]rpe['"]\]!?\)*\s*"""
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
        reason: 'read it through finiteNumberOrNull (M24-NF-RPE)');
    for (final MapEntry(:key, :value) in allowed.entries) {
      expect(seen[key] ?? 0, value,
          reason: 'allowed $key: the line is gone or repeated; '
              'update the allowance with what it reads now');
    }
  });

  test(
      "getSessionCompletedSets reads a set's rpe through finiteNumberOrNull "
      '(what lets the three Workout Zone lines through)', () {
    final body = _bodyOf(
            File('lib/features/workout/data/workout_service.dart')
                .readAsStringSync(),
            'getSessionCompletedSets')
        .replaceAll(RegExp(r'\s+'), '');
    expect(body.contains("'rpe':finiteNumberOrNull(row['rpe'],"), isTrue,
        reason: "getSessionCompletedSets' own code (not a comment, not "
            "another function): a resumed set's rpe is read through "
            'finiteNumberOrNull (M24-NF-RPE)');
    final raw = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final code = [
        for (final l in f.readAsLinesSync()) l.replaceFirst(RegExp('//.*'), '')
      ].join().replaceAll(RegExp(r'\s+'), '');
      if (code.contains("'rpe':row['rpe']")) raw.add(f.path);
    }
    expect(raw, isEmpty,
        reason: "no other read passes a row's rpe on raw (M24-NF-RPE)");
  });
}
