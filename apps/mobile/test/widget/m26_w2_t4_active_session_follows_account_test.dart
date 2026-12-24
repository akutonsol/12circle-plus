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
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, memberB, signInAs;
import '../support/workout_members_server.dart';

// Mission 26 · W2 · REVIEW_TIDY3-T4 (TRIAGE_M26 §2): the active session after
// Finish and End follows the ACCOUNT, not the container taken before the
// write.
//
// Finish (`_completeWorkout`) and End (`_endWorkoutOnce`,
// active_workout_screen.dart) take the app's container before their first
// await. A's write is slow, and A signs out and back in (A -> B -> A) before
// it lands. AccountScope has disposed A's first container and made a new one
// for A, whose Home read A's session — still in progress — before the write
// landed. `if (!appState.alive) return;` then skipped
// `app.invalidate(activeSessionProvider)` (on the disposed container): A's
// new Home kept offering to resume a workout already filed (or ended) until
// a restart. The session (a server read) is now re-read through
// `refreshForAccount` for [_owner] ahead of the alive-return.
//
// The restore state (`activeWorkoutRestorationProvider`) is NOT re-read in
// another generation: it hydrates the in-memory workout, which BASE already
// spares when another workout is open (`isStillThis`); left as it was (the
// decision-free part only).
//
// The real screen, the real auth client and the REAL AccountScope; the
// network is WorkoutMembersServer (support/), with A's write held. The
// session read is counted per member on every generation's container.
// MOCKED: the network; the post-finish reads (as the TIDY3 R1 test).
// HOW TO SEE IT FAIL: active_workout_screen.dart from
// cplus-run/mission26/impl/W2/before/ (logs/T4_before.log).
// M26 · W5 · REVIEW_W2 F8: the A -> B control asserts "nothing is re-read"
// only once A's released write HAS been answered (then the same settle as
// before). No expected value changed.

final _workout = WorkoutService().getSampleWorkouts().first;

/// M26 · W5 · REVIEW_W2 F8: [WorkoutMembersServer] that also knows which
/// requests have been answered, that is, handed back to the client (or
/// failed to it).
class _Tracked extends WorkoutMembersServer {
  final answered = <Asked>[];

  @override
  void reset() {
    super.reset();
    answered.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = asked.length;
    final answer = super.send(request);
    // WorkoutMembersServer notes the request before its first await.
    final ask = asked[at];
    try {
      return await answer;
    } finally {
      answered.add(ask);
    }
  }
}

bool _finishWrite(Asked a) => a.table == 'workout_logs' && a.method == 'POST';
bool _endWrite(Asked a) =>
    a.table == 'workout_sessions' &&
    a.method == 'PATCH' &&
    a.body.contains('abandoned');

void main() {
  late _Tracked server;
  final failures = <AppFailure>[];

  /// Reads of the active session, per member.
  final reads = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Tracked();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    failures.clear();
    reads.clear();
    setFailureSink(failures.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Override fixed<T>(FutureProvider<T> p, T value) =>
      p.overrideWith((ref) async => value);

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    memberPrefersMetricProvider.overrideWithValue(true),
    fixed(totalWorkoutCountProvider, 0),
    fixed(weeklyWorkoutCountProvider, 0),
    fixed(currentStreakProvider, 0),
    fixed(workoutHistoryProvider, const <Map<String, dynamic>>[]),
    fixed(completionRateProvider, 0.5),
    fixed(programAdherenceProvider, 0.5),
    fixed(personalRecordsProvider, const <Map<String, dynamic>>[]),
    fixed(loggedExerciseNamesProvider, const <String>[]),
    exerciseProgressionProvider
        .overrideWith((ref, name) async => const <Map<String, dynamic>>[]),
    fixed(todayScoreProvider, const <String, dynamic>{}),
    fixed(weekScoresProvider, const <Map<String, dynamic>>[]),
    fixed(myScoreProvider, null),
    fixed(recentScoreEventsProvider, const <Map<String, dynamic>>[]),
    fixed(myBadgeIdsProvider, const <String>{}),
    // The real read, counted.
    activeSessionProvider.overrideWith((ref) async {
      final who = ref.watch(currentUserProvider)?.id ?? 'nobody';
      reads[who] = (reads[who] ?? 0) + 1;
      final uid = Supabase.instance.client.auth.currentUser?.id;
      if (uid == null) return null;
      return ref.watch(workoutSessionManagerProvider).activeSession(uid);
    }),
  ];

  /// Home's Resume offer, as the banner reads it.
  Widget home(WidgetRef ref) {
    final session = ref.watch(activeSessionProvider);
    return Text('HOME resumable=${session.valueOrNull != null}');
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

  /// A's Home under the app's scope; A opens the Zone over it and warms up.
  Future<void> aInTheZone(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(AccountScope(overrides: overrides, child: _App(home)));
    await settle(t, 4);
    app(t).read(selectedWorkoutProvider.notifier).state = _workout;
    unawaited(
        GoRouter.of(t.element(find.byType(Scaffold).first)).push('/zone'));
    await settle(t);
    expect(find.text(_workout.title), findsOneWidget,
        reason: 'premise: the Zone is open');
    await t.tap(find.textContaining('Warmed Up'));
    await settle(t);
    expect(server.sessions.map((s) => s['user_id']), [memberA],
        reason: "premise: A's session is open");
  }

  /// Finish, with the `workout_logs` insert held.
  Future<Completer<void>> finishHeld(WidgetTester t) async {
    await aInTheZone(t);
    final hold = server.holds['POST workout_logs:$memberA'] = Completer<void>();
    await t.tap(find.textContaining('Finish Early'));
    await settle(t, 4);
    expect(server.writes(to: 'workout_logs').map((w) => w.who), [memberA],
        reason: 'premise: the save is out, as A');
    return hold;
  }

  /// End, with the abandon held.
  Future<Completer<void>> endHeld(WidgetTester t) async {
    await aInTheZone(t);
    final hold = Completer<void>();
    server.script.add((
      where: (Asked a) =>
          a.table == 'workout_sessions' &&
          a.method == 'PATCH' &&
          a.body.contains('abandoned'),
      // Made once released (the server's `overtaken`): `ok` changes the
      // row first, and only the answer waits.
      outcome: Outcome.overtaken,
      until: hold,
    ));
    await t.tap(find.byIcon(Icons.close).first);
    await settle(t, 5);
    expect(find.text('End Workout'), findsOneWidget,
        reason: 'premise: the End dialog is open');
    await t.tap(find.text('End Workout'));
    await settle(t, 5);
    expect(server.sessions.single['status'], 'in_progress',
        reason: 'premise: the abandon is out, not landed');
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

  for (final (what, held, landed, write) in [
    ('Finish', finishHeld, 'completed', _finishWrite),
    ('End', endHeld, 'abandoned', _endWrite),
  ]) {
    group(
        '$what (${what == 'Finish' ? '_completeWorkout' : '_endWorkoutOnce'})',
        () {
      testWidgets(
          "THE defect: A -> B -> A while $what's write is out, then it lands: "
          "A's NEW Home stops offering the workout", (t) async {
        final hold = await held(t);
        final first = app(t);
        await switchTo(t, memberB);
        await switchTo(t, memberA);
        expect(app(t), isNot(same(first)),
            reason: "premise: A's NEW generation");
        expect(homeText('HOME resumable=true'), findsOneWidget,
            reason: "premise: A's new Home read the session before the "
                'write landed');
        final before = reads[memberA]!;
        final ofB = reads[memberB];

        hold.complete();
        await settle(t, 30);
        expect(server.sessions.single['status'], landed, reason: 'premise');

        expect(reads[memberA], before + 1,
            reason: 'REVIEW_TIDY3-T4: `app.invalidate(activeSessionProvider)` '
                "ran on A's FIRST container, after the alive-return");
        expect(homeText('HOME resumable=false'), findsOneWidget,
            reason: "REVIEW_TIDY3-T4: A's new Home kept offering the "
                '$landed workout until a restart');
        expect(reads[memberB], ofB, reason: 'nothing was re-read for B');
        expect(t.takeException(), isNull);
        await unmount(t);
      });

      testWidgets(
          'control: A -> B while it is out, then it lands: nothing is re-read '
          'for B, or as A', (t) async {
        final hold = await held(t);
        await switchTo(t, memberB);
        final ofA = reads[memberA];
        final ofB = reads[memberB];
        hold.complete();
        // M26 · W5 · REVIEW_W2 F8: first until A's write HAS been answered,
        // then the same settle as before.
        await pumpUntil(t, () => server.answered.any(write),
            what: "A's held write answered");
        await settle(t, 30);
        expect(reads[memberB], ofB, reason: "the workout was A's");
        expect(reads[memberA], ofA, reason: 'A is not signed in');
        expect(homeText('HOME resumable=false'), findsOneWidget,
            reason: 'B has no workout');
        expect(t.takeException(), isNull);
        await unmount(t);
      });

      testWidgets('control: no switch: re-read once, as before', (t) async {
        final hold = await held(t);
        final before = reads[memberA]!;
        hold.complete();
        await settle(t, 30);
        expect(server.sessions.single['status'], landed, reason: 'premise');
        expect(reads[memberA], before + 1);
        expect(homeText('HOME resumable=false'), findsOneWidget);
        expect(reads[memberB], isNull, reason: 'B never read anything');
        expect(t.takeException(), isNull);
        await unmount(t);
      });
    });
  }
}

/// Home at `/` (and `/home`, where End goes), the Zone pushed over it. A
/// router of its own per account generation: AccountScope builds this again
/// for each.
class _App extends StatefulWidget {
  const _App(this.home);
  final Widget Function(WidgetRef) home;
  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  late final GoRouter _router = GoRouter(routes: [
    for (final path in ['/', '/home'])
      GoRoute(
          path: path,
          builder: (_, __) => Scaffold(
              body: Consumer(builder: (_, ref, __) => widget.home(ref)))),
    GoRoute(path: '/zone', builder: (_, __) => const ActiveWorkoutScreen()),
  ]);

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      MaterialApp.router(routerConfig: _router);
}
