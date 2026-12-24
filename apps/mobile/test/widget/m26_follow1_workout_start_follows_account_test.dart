import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, memberB, signInAs;
import '../support/workout_members_server.dart';

// Mission 26 · FOLLOW1 · the two open residuals of W2
// (active_workout_screen.dart `_startSession` / `_ensureSession`): the active
// session after a START follows the account.
//
// The session is opened, and A signs out and back in (A -> B -> A) before the
// write lands. A's new Home had read "no workout to resume". The re-read was
// `if (mounted) ref.invalidate(…)` after `_activate`, which by then had thrown
// on the gone widget, so A's new Home never offered the workout that is open.
// `_activate` now re-reads through `refreshForAccount` the moment the start is
// answered, before anything that needs the screen. The activation itself is
// unchanged (on a gone screen it still stops, and records it, as before).
//
// MOCKED: support/workout_members_server.dart; A's `workout_sessions` insert
// is held and made only on release (Outcome.overtaken). The session read is
// counted per member on every generation's container.
// HOW TO SEE IT FAIL: active_workout_screen.dart from
// cplus-run/mission26/impl/FOLLOW1/before/ (logs/WORKOUT_before.log).

final _workout = WorkoutService().getSampleWorkouts().first;

bool _create(Asked a) => a.table == 'workout_sessions' && a.method == 'POST';

void main() {
  final server = WorkoutMembersServer();
  final failures = <AppFailure>[];

  /// Reads of the active session, per member.
  final reads = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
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

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    memberPrefersMetricProvider.overrideWithValue(true),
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

  Future<void> openZone(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(AccountScope(overrides: overrides, child: _App(home)));
    await settle(t, 4);
    ProviderScope.containerOf(t.element(find.byType(MaterialApp)),
            listen: false)
        .read(selectedWorkoutProvider.notifier)
        .state = _workout;
    unawaited(
        GoRouter.of(t.element(find.byType(Scaffold).first)).push('/zone'));
    await settle(t);
    expect(find.text(_workout.title), findsOneWidget,
        reason: 'premise: the Zone is open');
  }

  Completer<void> holdCreate() {
    final hold = Completer<void>();
    server.script
        .add((where: _create, outcome: Outcome.overtaken, until: hold));
    return hold;
  }

  /// The Zone's own start, with the insert held (`_startSession`).
  Future<Completer<void>> startHeld(WidgetTester t) async {
    final hold = holdCreate();
    await openZone(t);
    await pumpUntil(t, () => server.asked.any(_create),
        what: 'the start is out');
    expect(server.sessions, isEmpty, reason: 'premise: not landed');
    return hold;
  }

  /// The start failed; the first set confirmed opens the session, held
  /// (`_ensureSession`).
  Future<Completer<void>> ensureHeld(WidgetTester t) async {
    server.script.add((where: _create, outcome: Outcome.refused, until: null));
    await openZone(t);
    await t.tap(find.textContaining('Warmed Up'));
    await settle(t);
    expect(server.sessions, isEmpty, reason: 'premise: the start failed');
    final hold = holdCreate();
    await t.tap(find.bySemanticsLabel('Log set').first);
    await pumpUntil(t, () => server.asked.where(_create).length == 2,
        what: 'the second start is out');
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

  for (final (what, held) in [
    ('the start (`_startSession`)', startHeld),
    ("the first set's start (`_ensureSession`)", ensureHeld),
  ]) {
    group(what, () {
      testWidgets(
          "THE defect: A -> B -> A while it is out, then it lands: A's NEW "
          'Home offers the workout', (t) async {
        final hold = await held(t);
        await switchTo(t, memberB);
        await switchTo(t, memberA);
        expect(homeText('HOME resumable=false'), findsOneWidget,
            reason: "premise: A's new Home read before the write landed");
        final before = reads[memberA]!;
        final ofB = reads[memberB];

        hold.complete();
        await settle(t, 30);
        expect(server.sessions.map((s) => s['status']), ['in_progress'],
            reason: 'premise');

        expect(reads[memberA], before + 1,
            reason: 'the re-read sat behind the activation on the gone screen');
        expect(homeText('HOME resumable=true'), findsOneWidget);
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
        await pumpUntil(t, () => server.sessions.isNotEmpty,
            what: "A's held write made");
        await settle(t, 30);
        expect(reads[memberB], ofB, reason: "the workout was A's");
        expect(reads[memberA], ofA, reason: 'A is not signed in');
        expect(homeText('HOME resumable=false'), findsOneWidget,
            reason: 'B has no workout');
        expect(t.takeException(), isNull);
        await unmount(t);
      });

      testWidgets('control: no switch: read again once, as before', (t) async {
        final hold = await held(t);
        final before = reads[memberA]!;
        hold.complete();
        await settle(t, 30);
        expect(server.sessions.map((s) => s['status']), ['in_progress'],
            reason: 'premise');
        expect(reads[memberA], before + 1);
        expect(homeText('HOME resumable=true'), findsOneWidget);
        expect(t.takeException(), isNull);
        await unmount(t);
      });
    });
  }
}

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
