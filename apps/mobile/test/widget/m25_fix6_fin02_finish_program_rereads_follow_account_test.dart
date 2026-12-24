import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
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

// Mission 25 · FIX6 · M25-FIN-02 (REVIEW_FINAL_COMBINED): Finish's three
// program re-reads follow the ACCOUNT, as TIDY3 made its fourteen do.
//
// Finish (`_completeWorkout`, active_workout_screen.dart) takes the app's
// container before its first await. A finishes, the save is slow, and A
// signs out and back in (A -> B -> A) before it lands. TIDY3 moved fourteen
// server-derived re-reads ahead of `if (!appState.alive) return;` through
// `refreshForAccount`, but left three behind it on the captured container:
// the assigned workouts, today's workout and the assigned program. They are
// server reads too (TIDY3 called them restore-state; they are not). After
// A -> B -> A the alive-return (the dead container's state) skipped them, so
// A's NEW Home, which read today's workout before the save landed, kept
// offering the training day just finished until something else re-read it.
//
// The three now go through `refreshForAccount` with the fourteen
// (`_refreshWhatAFinishChanged`): A's generation NOW, never a disposed
// container, never another account's. The in-memory workout and the
// restore-state handling (the active session and the restoration) after the
// alive-return are unchanged.
//
// The real screen, the real auth client and the REAL AccountScope; the
// network is WorkoutMembersServer (support/), with A's `workout_logs` insert
// held: the slow save. The three reads are overridden on every generation's
// container (AccountScope.overrides) and counted per member, as
// m25_tidy3_r1_finish_refresh_follows_account_test.dart does for the
// fourteen. MOCKED: the network; the three reads.
// HOW TO SEE IT FAIL: active_workout_screen.dart from
// cplus-run/mission25/impl/FIX6/before/ (logs/FIN02_before.log).

final _workout = WorkoutService().getSampleWorkouts().first;

/// The three program re-reads, by the name the counts use.
const _three = ['assigned workouts', "today's workout", 'assigned program'];

/// Each of the three read again exactly once.
final _once = {for (final name in _three) name: 1};

/// How many more times each of the three was read than [before].
Map<String, int> _again(Map<String, int> now, Map<String, int> before) =>
    {for (final name in _three) name: (now[name] ?? 0) - (before[name] ?? 0)};

void main() {
  late WorkoutMembersServer server;
  final failures = <AppFailure>[];

  /// Reads of each of the three, per member.
  final reads = <String, Map<String, int>>{};

  /// Today's workout as the server holds it, per member: its title, or
  /// 'done' once it is filed.
  final today = <String, String>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    failures.clear();
    reads.clear();
    today
      ..clear()
      ..addAll({memberA: 'Day 3', memberB: 'Day 9'});
    setFailureSink(failures.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  void count(Ref ref, String name) {
    final uid = ref.watch(currentUserProvider)?.id ?? 'nobody';
    final of = reads.putIfAbsent(uid, () => {});
    of[name] = (of[name] ?? 0) + 1;
  }

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    memberPrefersMetricProvider.overrideWithValue(true),
    assignedWorkoutsProvider.overrideWith((ref) async {
      count(ref, 'assigned workouts');
      return const <Workout>[];
    }),
    todaysWorkoutProvider.overrideWith((ref) async {
      count(ref, "today's workout");
      return {'title': today[ref.watch(currentUserProvider)?.id]};
    }),
    myAssignedProgramProvider.overrideWith((ref) async {
      count(ref, 'assigned program');
      return const <String, dynamic>{'id': 'program-1'};
    }),
  ];

  /// Home: the three, as Home and the Workouts tab hold them.
  Widget home(WidgetRef ref) {
    ref.watch(assignedWorkoutsProvider);
    ref.watch(myAssignedProgramProvider);
    final t = ref.watch(todaysWorkoutProvider).valueOrNull?['title'];
    return Text('HOME today=$t');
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
    expect(homeText('HOME today=Day 3'), findsOneWidget, reason: 'premise');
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
      "A's NEW Home re-reads the three program reads", (t) async {
    final hold = await aFinishesHeld(t);
    final first = app(t);
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    expect(app(t), isNot(same(first)), reason: "premise: A's NEW generation");
    expect(app(t).read(accountGenerationProvider).number, 2,
        reason: 'premise: A -> B -> A');
    expect(homeText('HOME today=Day 3'), findsOneWidget,
        reason: "premise: A's new Home read today's workout before the save "
            'landed');
    final before = Map.of(reads[memberA]!);
    final ofB = Map.of(reads[memberB]!);

    today[memberA] = 'done'; // what the server holds once it is filed
    hold.complete();
    await settle(t, 30);
    expect(server.sessions.single['status'], 'completed',
        reason: 'premise: the workout was filed and its session completed');

    expect(_again(reads[memberA]!, before), _once,
        reason: "M25-FIN-02: `!appState.alive` (A's FIRST container, "
            "disposed) skipped the three in A's new generation");
    expect(homeText('HOME today=done'), findsOneWidget,
        reason: "M25-FIN-02: A's new Home kept offering the training day "
            'just finished');
    expect(reads[memberB], ofB, reason: 'nothing was re-read for B');
    expect(t.takeException(), isNull);
    await unmount(t);
  });

  testWidgets(
      'control: A -> B while it is out, then it lands: nothing is re-read '
      "for B, and B's Home is untouched", (t) async {
    final hold = await aFinishesHeld(t);
    await switchTo(t, memberB);
    expect(homeText('HOME today=Day 9'), findsOneWidget,
        reason: "premise: B's");
    final ofB = Map.of(reads[memberB]!);
    final ofA = Map.of(reads[memberA]!);

    today[memberA] = 'done';
    hold.complete();
    await settle(t, 30);
    expect(reads[memberB], ofB, reason: "the workout was A's");
    expect(reads[memberA], ofA, reason: 'A is not signed in');
    expect(homeText('HOME today=Day 9'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmount(t);
  });

  testWidgets('control: no switch: the three are re-read once, as before',
      (t) async {
    final hold = await aFinishesHeld(t);
    final before = Map.of(reads[memberA]!);
    today[memberA] = 'done';
    hold.complete();
    await settle(t, 30);
    expect(find.byType(WorkoutCompleteDialog), findsOneWidget,
        reason: 'premise: filed and celebrated');
    expect(_again(reads[memberA]!, before), _once);
    expect(homeText('HOME today=done'), findsOneWidget);
    expect(reads[memberB], isNull, reason: 'B never read anything');
    expect(failures, isEmpty);
    expect(t.takeException(), isNull);
    await unmount(t);
  });
}
