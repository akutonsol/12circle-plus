import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_session_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/in_memory_workout_session_store.dart';
import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, memberB, signInAs;
import '../support/workout_members_server.dart';

// Mission 25 · TIDY3 · REVIEW_FIX5 N3 / FIX5 residual R2: what the session
// manager's own abandons change is re-read for the member whose sessions
// they were, in that member's generation NOW.
//
// The app's manager (`workoutSessionManagerProvider`, workout_provider.dart)
// re-read the four things an abandon changes (DONE RATE, PRs, logged names,
// progression: `refreshAfterAbandoned`) through the container that built it.
// Its abandons answer after a wait. When A's duplicate open sessions were
// being closed (`activeSession`, the defensive clean-up) and A signed out
// and back in meanwhile (A -> B -> A), that container was A's FIRST one,
// disposed by AccountScope: the re-read did nothing, and A's new screens
// kept the rate and PRs they had read before the abandon landed.
//
// The manager now says WHOSE sessions it abandoned (the `userId` it was
// asked for), and the app's manager re-reads through `refreshForAccount`
// (account_scope.dart) for that member: their generation now, never a
// disposed container, never another account's.
//
// The real AccountScope and the real auth client; the session store is the
// in-memory one (support/), its abandon held; the four reads are
// overridden on every generation's container and counted per member.
// MOCKED: the session store; the four reads.
// HOW TO SEE IT FAIL: workout_provider.dart and workout_session_manager.dart
// from cplus-run/mission25/impl/TIDY3/before/ (logs/R2_before.log).

final _workout = WorkoutService().getSampleWorkouts().first;

const _four = ['completion rate', 'PRs', 'logged names', 'progression'];

/// The session store, with its abandon held while [held] is set.
class _SlowStore extends InMemoryWorkoutSessionStore {
  Completer<void>? held;

  @override
  Future<void> abandonSessions(Iterable<String> sessionIds) async {
    final h = held;
    if (h != null) await h.future;
    return super.abandonSessions(sessionIds);
  }
}

/// How many more times each of the four was read than [before].
Map<String, int> _again(Map<String, int> now, Map<String, int> before) =>
    {for (final name in _four) name: (now[name] ?? 0) - (before[name] ?? 0)};

final _once = {for (final name in _four) name: 1};
final _never = {for (final name in _four) name: 0};

void main() {
  late _SlowStore store;
  final failures = <AppFailure>[];

  /// Reads of each of the four, per member.
  final reads = <String, Map<String, int>>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(WorkoutMembersServer());
  });

  setUp(() async {
    store = _SlowStore();
    failures.clear();
    reads.clear();
    setFailureSink(failures.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  void count(Ref ref, String name) {
    final uid = ref.watch(currentUserProvider)?.id ?? 'nobody';
    final of = reads.putIfAbsent(uid, () => {});
    of[name] = (of[name] ?? 0) + 1;
  }

  List<Override> overrides() => [
        workoutSessionStoreProvider.overrideWithValue(store),
        completionRateProvider.overrideWith((ref) async {
          count(ref, 'completion rate');
          return 0.5;
        }),
        personalRecordsProvider.overrideWith((ref) async {
          count(ref, 'PRs');
          return const <Map<String, dynamic>>[];
        }),
        loggedExerciseNamesProvider.overrideWith((ref) async {
          count(ref, 'logged names');
          return const <String>[];
        }),
        exerciseProgressionProvider.overrideWith((ref, name) async {
          count(ref, 'progression');
          return const <Map<String, dynamic>>[];
        }),
      ];

  Widget home(WidgetRef ref) {
    ref.watch(completionRateProvider);
    ref.watch(personalRecordsProvider);
    ref.watch(loggedExerciseNamesProvider);
    ref.watch(exerciseProgressionProvider('Squat'));
    return Text('HOME of ${ref.watch(currentUserProvider)?.id}');
  }

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  ProviderContainer app(WidgetTester t) =>
      ProviderScope.containerOf(t.element(find.byType(MaterialApp)),
          listen: false);

  /// A's Home under the app's scope; A holds two open sessions (as a
  /// pre-migration database may), and the app's manager is closing the older
  /// one with the abandon held.
  Future<(Completer<void>, Future<WorkoutSessionRecord?>)> aCleanUpHeld(
      WidgetTester t) async {
    await t.pumpWidget(AccountScope(
      overrides: overrides(),
      child: MaterialApp(
          home: Scaffold(body: Consumer(builder: (_, ref, __) => home(ref)))),
    ));
    await settle(t);
    expect(find.text('HOME of $memberA'), findsOneWidget, reason: 'premise');
    await t.runAsync(() => WorkoutSessionManager(store)
        .startWorkout(userId: memberA, workout: _workout));
    store.rows.add({...store.rows.single, 'id': 'session-dup'});
    final hold = store.held = Completer<void>();
    final closing =
        app(t).read(workoutSessionManagerProvider).activeSession(memberA);
    await settle(t, 2);
    expect(store.rows.where((r) => r['status'] == 'in_progress'), hasLength(2),
        reason: 'premise: the abandon is out');
    return (hold, closing);
  }

  Future<void> switchTo(WidgetTester t, String uid) async {
    await t.runAsync(() => signInAs(uid));
    await settle(t);
  }

  Future<void> land(WidgetTester t, Completer<void> hold,
      Future<WorkoutSessionRecord?> closing) async {
    hold.complete();
    await t.runAsync(() => closing);
    await settle(t);
    expect(store.rows.map((r) => r['status']), contains('abandoned'),
        reason: 'premise: the duplicate was abandoned');
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  testWidgets(
      "THE defect: A -> B -> A while the manager's abandon is out, then it "
      "lands: A's NEW screens re-read all four", (t) async {
    final (hold, closing) = await aCleanUpHeld(t);
    final first = app(t);
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    expect(app(t), isNot(same(first)), reason: "premise: A's NEW generation");
    expect(app(t).read(accountGenerationProvider).number, 2,
        reason: 'premise: A -> B -> A');
    final before = Map.of(reads[memberA]!);
    final ofB = Map.of(reads[memberB]!);

    await land(t, hold, closing);
    expect(_again(reads[memberA]!, before), _once,
        reason: "TIDY3 R2: re-read through A's FIRST container, disposed: "
            "A's new screens kept what they read before the abandon landed");
    expect(reads[memberB], ofB, reason: 'nothing was re-read for B');
    expect(t.takeException(), isNull);
    await unmount(t);
  });

  testWidgets(
      'control: A -> B while it is out, then it lands: nothing is re-read '
      'for B (nor for A, who is not signed in)', (t) async {
    final (hold, closing) = await aCleanUpHeld(t);
    await switchTo(t, memberB);
    final ofB = Map.of(reads[memberB]!);
    final ofA = Map.of(reads[memberA]!);

    await land(t, hold, closing);
    expect(_again(reads[memberB]!, ofB), _never,
        reason: "the abandoned sessions were A's");
    expect(reads[memberA], ofA);
    expect(t.takeException(), isNull);
    await unmount(t);
  });

  testWidgets('control: no switch: all four are re-read, as before', (t) async {
    final (hold, closing) = await aCleanUpHeld(t);
    final before = Map.of(reads[memberA]!);
    await land(t, hold, closing);
    expect(_again(reads[memberA]!, before), _once);
    expect(reads[memberB], isNull, reason: 'B never read anything');
    expect(failures, isEmpty);
    expect(t.takeException(), isNull);
    await unmount(t);
  });
}
