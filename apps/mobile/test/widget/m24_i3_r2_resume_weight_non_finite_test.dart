import 'dart:convert';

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

// Mission 24 · Item 3 · batch JR · M24-NF-R2 (REVIEW_N4 §6, N4-4; impl/N4
// notes R-2) · resuming a workout with a set whose stored weight cannot be
// read as a number.
//
// `workout_set_logs.weight_kg` is `numeric` with no precision (001:165), so
// it can hold NaN and ±Infinity; PostgREST sends them as the JSON strings
// "NaN", "Infinity", "-Infinity". `getSessionCompletedSets` passed the raw
// value on as the set's `'weight'`, and the Workout Zone read it with a bare
// `as num?`:
//   - the set row (`savedWeightKg`) threw in build: the resumed set did not
//     draw;
//   - the finish dialog's Volume (`sessionVolumeKg`) threw inside the
//     non-dismissible WorkoutCompleteDialog, after the session was filed;
//   - `_persistFromState` and `_editCompletedSet` threw on the next save or
//     correction of that set.
// The read now goes through `finiteNumberOrNull` (core/utils/finite_number
// .dart), so an unreadable weight is what a missing (null) one already is at
// every one of those sites, and it is reported with the column.
//
// THE CONSEQUENCE, stated and pinned (REVIEW_N4 §6): a missing weight, at
// `_persistFromState`, is `?? set.weightKg ?? 0`. So the next save of such a
// set (a note, say) writes the set's PRESCRIBED weight (or 0) over the stored
// unreadable value — exactly what it already writes for a stored null. Keeping
// the stored value instead would be a new rule (send no weight when none is
// known); that is not done here.
//
// What the server can send: NaN, ±Infinity and null (the column is nullable,
// with no precision). A finite number arrives as a JSON number; the string
// number case ("80.5") is a pin of `finiteNumberOrNull`'s rule (read as that
// number), not a fail-first claim about the server.
//
// The real screen, auth client and services; only the network is faked
// (WorkoutMembersServer). MOCKED.
// HOW TO SEE IT FAIL: workout_service.dart from
// cplus-run/mission24/impl/I3_JR/before/.

final _workout = WorkoutService().getSampleWorkouts().first;
final _ex = _workout.exercises.first;
final _set1 = _ex.sets[0]; // prescribed 8 × 60 kg
final _set2 = _ex.sets[1];

Map<String, Object?> _snap(Workout w) => Map<String, Object?>.from(
    jsonDecode(jsonEncode(workoutToSnapshot(w))) as Map);

/// (case, `weight_kg` as PostgREST sends it, what the set's weight must read
/// as). 72.5 is not the prescription (60), so a save that kept it is told
/// apart from one that wrote the prescription.
const _cases = <(String, Object?, double?)>[
  ('NaN', 'NaN', null),
  ('Infinity', 'Infinity', null),
  ('-Infinity', '-Infinity', null),
  ('a string number (a pin)', '80.5', 80.5),
  ('null (the existing rule)', null, null),
  ('a normal value', 72.5, 72.5),
];

bool _unreadable(Object? v) =>
    v is String && double.tryParse(v)?.isFinite != true;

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

  List<AppFailure> weightReports() => [
        for (final f in failures)
          if ('${f.error}'.contains('workout_set_logs.weight_kg')) f
      ];

  /// A's unfinished session of [_workout]: set 1 done with [weight], set 2
  /// done with 8 × 100 kg.
  String seed(Object? weight) {
    final row = server.seedSession(memberA,
        workoutId: _workout.id,
        title: _workout.title,
        snapshot: _snap(_workout));
    final sid = row['id'] as String;
    for (final (id, set, kg) in [
      ('log-1', _set1, weight),
      ('log-2', _set2, 100)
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
  Future<void> resume(WidgetTester t, Object? weight) async {
    seed(weight);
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

  group('M24-NF-R2 · the read: getSessionCompletedSets', () {
    for (final (name, stored, want) in _cases) {
      test('a stored weight of $name', () async {
        final sid = seed(stored);
        final got = await WorkoutService().getSessionCompletedSets(sid);
        final set1 =
            got[_ex.instanceId]!.singleWhere((r) => r['set_id'] == _set1.id);
        expect(set1['weight'], want,
            reason: 'an unreadable weight is read as a missing one');
        expect(weightReports(), hasLength(_unreadable(stored) ? 1 : 0),
            reason: 'reported with its column when it cannot be read, '
                'and only then');
        if (_unreadable(stored)) {
          expect('${weightReports().single.error}', contains('$stored'));
        }
      });
    }
  });

  group('M24-NF-R2 · the cold-start restore (workout_restoration.dart)', () {
    for (final (name, stored, want) in _cases) {
      test('a stored weight of $name', () async {
        seed(stored);
        final restored =
            await c.read(workoutSessionRestorerProvider).restore(memberA);
        expect(restored, isNotNull, reason: 'premise: the session restores');
        expect(restored!.setState[_set1.id]?['completed'], isTrue);
        expect(restored.setState[_set1.id]?['weight'], want);
        expect(restored.setState[_set2.id]?['weight'], 100);
      });
    }
  });

  group('M24-NF-R2 · the Zone: the resumed set and the finish dialog', () {
    for (final (name, stored, want) in _cases) {
      testWidgets(
          'a stored weight of $name: the set draws, and Finish shows '
          'its figures', (t) async {
        await resume(t, stored);
        expect(row(0), findsOneWidget,
            reason: 'THE defect: the resumed set threw in build');
        // A done set shows its recorded weight; a missing one is "—".
        final shown =
            want == null ? '—' : want.toStringAsFixed(1).replaceAll('.0', '');
        expect(textsIn(t, row(0)), contains(shown));
        expect(textsIn(t, row(1)), contains('100'));

        await t.tap(find.textContaining('Finish Early'));
        await settle(t);
        expect(find.byType(WorkoutCompleteDialog), findsOneWidget,
            reason: 'THE defect: the finish dialog threw after the session '
                'was filed');
        final dialog =
            t.widget<WorkoutCompleteDialog>(find.byType(WorkoutCompleteDialog));
        expect(dialog.setsLogged, 2);
        // A set with no weight adds nothing to Volume (sessionVolumeKg).
        expect(dialog.volumeKg, 8 * 100 + 8 * (want ?? 0));
        expect(find.text('Volume'), findsOneWidget);
        expect(server.sessions.single['status'], 'completed',
            reason: 'premise: the session was filed');
        await close(t);
      });
    }
  });

  group('M24-NF-R2 · the next save of that set (the stated consequence)', () {
    for (final (name, stored, want) in _cases) {
      testWidgets(
          'a stored weight of $name: a note on the resumed set writes '
          '${want == null ? 'the PRESCRIBED weight (60), as for a stored null' : 'its weight back ($want)'}',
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
        final writes = [
          for (final a in server.asked.skip(mark))
            if (a.table == 'workout_set_logs' &&
                a.method != 'GET' &&
                '${Uri.decodeQueryComponent(a.query)}${a.body}'
                    .contains(_set1.id))
              Map<String, Object?>.from(jsonDecode(a.body) as Map)
        ];
        expect(writes, isNotEmpty, reason: 'premise: the note was saved');
        for (final w in writes) {
          expect(w['weight_kg'], want ?? _set1.weightKg,
              reason: 'exactly what is written: the stored weight when it '
                  'reads, else the prescription (as for a stored null)');
          expect(w['completed'], isTrue);
          expect(w['notes'], 'felt heavy');
        }
        final stored1 =
            server.setLogs.singleWhere((r) => r['set_id'] == _set1.id);
        expect(stored1['weight_kg'], want ?? _set1.weightKg);
        expect(_set1.weightKg, 60, reason: 'premise: the prescription');
        await close(t);
      });
    }
  });
}
