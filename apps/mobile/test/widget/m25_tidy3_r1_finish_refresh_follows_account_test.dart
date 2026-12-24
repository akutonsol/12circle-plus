import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, memberB, signInAs;
import '../support/workout_members_server.dart';

// Mission 25 · TIDY3 · REVIEW_FIX5 N3 / FIX5 residual R1: a finished
// workout's server-derived re-reads follow the ACCOUNT, not the container
// taken before the save.
//
// Finish (`_completeWorkout`, active_workout_screen.dart) takes the app's
// container before its first await. A finishes, the save is slow, and A
// signs out and back in (A -> B -> A) before it lands. AccountScope has
// disposed A's first container and made a new one for A. When the save
// lands A is signed in again, so every owner check passes, but
// `if (!appState.alive) return;` (the dead container's state) skipped all
// fourteen re-reads of what the server now holds: totals, streak, history,
// completion rate, adherence, PRs, logged names, progression, scores and
// badges. A's NEW Home, which read them before the save landed, kept the
// pre-workout streak and score until a restart.
//
// Those fourteen now go through `refreshForAccount` (account_scope.dart)
// ahead of the alive-return: A's generation NOW is refreshed, never a
// disposed container, never another account's. The in-memory workout and
// the restore-state handling after the alive-return are unchanged.
//
// The real screen, the real auth client and the REAL AccountScope; the
// network is WorkoutMembersServer (support/), with A's `workout_logs`
// insert held: the slow save. The fourteen reads are overridden on every
// generation's container (AccountScope.overrides) and counted per member.
// MOCKED: the network; the fourteen reads.
// HOW TO SEE IT FAIL: active_workout_screen.dart from
// cplus-run/mission25/impl/TIDY3/before/ (logs/R1_before.log).

final _workout = WorkoutService().getSampleWorkouts().first;

/// The fourteen re-reads, by the name the counts use.
const _fourteen = [
  'total',
  'weekly',
  'streak',
  'history',
  'completion rate',
  'adherence',
  'PRs',
  'logged names',
  'progression',
  'today score',
  'week scores',
  'my score',
  'score events',
  'badges',
];

/// Each of the fourteen read again exactly once.
final _once = {for (final name in _fourteen) name: 1};

/// How many more times each of the fourteen was read than [before].
Map<String, int> _again(Map<String, int> now, Map<String, int> before) => {
      for (final name in _fourteen) name: (now[name] ?? 0) - (before[name] ?? 0)
    };

void main() {
  late WorkoutMembersServer server;
  final failures = <AppFailure>[];

  /// Reads of each of the fourteen, per member.
  final reads = <String, Map<String, int>>{};

  /// The streak the server holds, per member.
  final streak = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    failures.clear();
    reads.clear();
    streak
      ..clear()
      ..addAll({memberA: 3, memberB: 7});
    setFailureSink(failures.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  void count(Ref ref, String name) {
    final uid = ref.watch(currentUserProvider)?.id ?? 'nobody';
    final of = reads.putIfAbsent(uid, () => {});
    of[name] = (of[name] ?? 0) + 1;
  }

  Override counted<T>(String name, FutureProvider<T> p, T value) =>
      p.overrideWith((ref) async {
        count(ref, name);
        return value;
      });

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    memberPrefersMetricProvider.overrideWithValue(true),
    counted('total', totalWorkoutCountProvider, 0),
    counted('weekly', weeklyWorkoutCountProvider, 0),
    currentStreakProvider.overrideWith((ref) async {
      count(ref, 'streak');
      return streak[ref.watch(currentUserProvider)?.id] ?? 0;
    }),
    counted('history', workoutHistoryProvider, const <Map<String, dynamic>>[]),
    counted('completion rate', completionRateProvider, 0.5),
    counted('adherence', programAdherenceProvider, 0.5),
    counted('PRs', personalRecordsProvider, const <Map<String, dynamic>>[]),
    counted('logged names', loggedExerciseNamesProvider, const <String>[]),
    exerciseProgressionProvider.overrideWith((ref, name) async {
      count(ref, 'progression');
      return const <Map<String, dynamic>>[];
    }),
    counted('today score', todayScoreProvider, const <String, dynamic>{}),
    counted('week scores', weekScoresProvider, const <Map<String, dynamic>>[]),
    counted('my score', myScoreProvider, null),
    counted('score events', recentScoreEventsProvider,
        const <Map<String, dynamic>>[]),
    counted('badges', myBadgeIdsProvider, const <String>{}),
  ];

  /// Home: every one of the fourteen, as the app's surfaces hold them.
  Widget home(WidgetRef ref) {
    ref.watch(totalWorkoutCountProvider);
    ref.watch(weeklyWorkoutCountProvider);
    ref.watch(workoutHistoryProvider);
    ref.watch(completionRateProvider);
    ref.watch(programAdherenceProvider);
    ref.watch(personalRecordsProvider);
    ref.watch(loggedExerciseNamesProvider);
    ref.watch(exerciseProgressionProvider('Squat'));
    ref.watch(todayScoreProvider);
    ref.watch(weekScoresProvider);
    ref.watch(myScoreProvider);
    ref.watch(recentScoreEventsProvider);
    ref.watch(myBadgeIdsProvider);
    return Text('HOME streak=${ref.watch(currentStreakProvider).valueOrNull}');
  }

  Future<void> settle(WidgetTester t, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Finder homeText(String text) => find.text(text, skipOffstage: false);

  ProviderContainer app(WidgetTester t) =>
      ProviderScope.containerOf(t.element(find.byType(MaterialApp)),
          listen: false);

  /// A's Home under the app's scope; A opens the Zone over it, warms up, and
  /// presses Finish with the `workout_logs` insert held.
  Future<Completer<void>> aFinishesHeld(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(AccountScope(
      overrides: overrides,
      child: MaterialApp(
          home: Scaffold(body: Consumer(builder: (_, ref, __) => home(ref)))),
    ));
    await settle(t, 4);
    expect(homeText('HOME streak=3'), findsOneWidget, reason: 'premise');
    app(t).read(selectedWorkoutProvider.notifier).state = _workout;
    unawaited(Navigator.of(t.element(find.byType(Scaffold).first)).push(
        MaterialPageRoute<void>(builder: (_) => const ActiveWorkoutScreen())));
    await settle(t);
    expect(find.text(_workout.title), findsOneWidget,
        reason: 'premise: the Zone is open');
    await t.tap(find.textContaining('Warmed Up'));
    await settle(t);
    expect(server.sessions.map((s) => s['user_id']), [memberA],
        reason: "premise: A's session is open");
    final hold = server.holds['POST workout_logs:$memberA'] = Completer<void>();
    await t.tap(find.textContaining('Finish Early'));
    await settle(t, 4);
    expect(server.writes(to: 'workout_logs').map((w) => w.who), [memberA],
        reason: 'premise: the save is out, as A');
    return hold;
  }

  Future<void> switchTo(WidgetTester t, String uid) async {
    await t.runAsync(() => signInAs(uid));
    await settle(t);
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  testWidgets(
      "THE defect: A -> B -> A while Finish's save is out, then it lands: "
      "A's NEW Home re-reads all fourteen", (t) async {
    final hold = await aFinishesHeld(t);
    final first = app(t);
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    expect(app(t), isNot(same(first)), reason: "premise: A's NEW generation");
    expect(app(t).read(accountGenerationProvider).number, 2,
        reason: 'premise: A -> B -> A');
    expect(homeText('HOME streak=3'), findsOneWidget,
        reason: "premise: A's new Home read the streak before the save landed");
    final before = Map.of(reads[memberA]!);
    final ofB = Map.of(reads[memberB]!);

    streak[memberA] = 4; // what the server holds once the workout is filed
    hold.complete();
    await settle(t, 30);
    expect(server.sessions.single['status'], 'completed',
        reason: 'premise: the workout was filed and its session completed');

    expect(_again(reads[memberA]!, before), _once,
        reason: "TIDY3 R1: `!appState.alive` (A's FIRST container, "
            "disposed) skipped every re-read in A's new generation");
    expect(homeText('HOME streak=4'), findsOneWidget,
        reason: "TIDY3 R1: A's new Home kept the pre-workout streak");
    expect(reads[memberB], ofB, reason: 'nothing was re-read for B');
    expect(t.takeException(), isNull);
    await unmount(t);
  });

  testWidgets(
      'control: A -> B while it is out, then it lands: nothing is re-read '
      "for B, and B's Home is untouched", (t) async {
    final hold = await aFinishesHeld(t);
    await switchTo(t, memberB);
    expect(homeText('HOME streak=7'), findsOneWidget, reason: "premise: B's");
    final ofB = Map.of(reads[memberB]!);
    final ofA = Map.of(reads[memberA]!);

    streak[memberA] = 4;
    hold.complete();
    await settle(t, 30);
    expect(reads[memberB], ofB, reason: "the workout was A's");
    expect(reads[memberA], ofA, reason: 'A is not signed in');
    expect(homeText('HOME streak=7'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmount(t);
  });

  testWidgets('control: no switch: all fourteen are re-read, as before',
      (t) async {
    final hold = await aFinishesHeld(t);
    final before = Map.of(reads[memberA]!);
    streak[memberA] = 4;
    hold.complete();
    await settle(t, 30);
    expect(find.byType(WorkoutCompleteDialog), findsOneWidget,
        reason: 'premise: filed and celebrated');
    expect(_again(reads[memberA]!, before), _once);
    expect(homeText('HOME streak=4'), findsOneWidget);
    expect(reads[memberB], isNull, reason: 'B never read anything');
    expect(failures, isEmpty);
    expect(t.takeException(), isNull);
    await unmount(t);
  });
}
