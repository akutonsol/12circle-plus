// M32 CN-1 · journeys 12–13 (ending coaching → access revoked) walked by two
// actors over one shared fake backend.
//
// Source: docs/WEEK1_ACCEPTANCE_WALKTHROUGH.md §12–§13.
// Harness: test/journeys/m32_cn1_backend.dart (read its header first). The
// client's side is driven through the real Profile coach card
// ([MyCoachSection]) and the real router gate ([PaywallGate]).
//
// Not encoded here:
//   * pending OD-13a (DD-B2) — how the client REACHES Cancel Coach. Profile
//     shows the coach card only when coaching_mode is coach_guided
//     (profile_screen.dart:447), and an approval-linked client is never put
//     in that mode, so the walkthrough's "Profile → Cancel Coach" entry point
//     is not asserted either way: the card is mounted directly.
//   * migration 200 — after ClientC joins CoachB, CoachB cannot read CoachA's
//     programs. Server-side and unapplied; only "ClientC still can" (their own
//     history) is asserted.
//   * migrations 193/195 and the #160 deploy — the server refusing a booking
//     with CoachA and `ai-coach` answering `plan_required`. Server-side only;
//     the client gates are asserted, the server refusals are not mocked.
//
// Each walkthrough step not asserted says why ("NOT COVERED: …"); a step that
// stands in for a reopen or a pull says so ("STAND-IN").

import 'package:circle_fitness/core/router/app_router.dart' show routerProvider;
import 'package:circle_fitness/features/auth/domain/auth_provider.dart'
    show currentUserProfileProvider;
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart'
    show assignedCoachProvider, myCoachesProvider;
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider, clientWorkoutLogsProvider;
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/presentation/paywall_gate.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart'
    show MyCoachSection;
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart'
    show assignedWorkoutsProvider, workoutHistoryProvider;
import 'package:circle_fitness/features/workout/domain/workout_session_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'm32_cn1_backend.dart';

late CnBackend backend;
final _devices = <Device>[];

/// The local date every test runs on (kept clear of midnight in setUp).
late DateTime _day0;

Device _device(String uid) {
  final d = Device(backend, uid);
  _devices.add(d);
  return d;
}

const _days = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'
];

/// J5–J8 through the app: ClientC becomes CoachA's client, is assigned a
/// program with a day for today, and finishes that day once. Real-async.
Future<void> _coachedAndTrained(Device coach, Device client) async {
  await backend.turn(client);
  await CoachRelationshipService().requestCoach(coachA);
  await backend.turn(coach);
  final rel = backend.rows('coach_client_relationships').single;
  await CoachRelationshipService()
      .approveRequest(rel['id'] as String, clientC, expectedUid: coachA);
  final svc = CoachProgramService();
  final program = await svc.createProgram({'name': 'Beta week 1', 'duration_weeks': 4});
  await svc.addWorkoutToProgram(program['id'] as String, {
    'title': 'Lower body A',
    'week_number': 1,
    'day_of_week': _days[_day0.weekday - 1],
    'sort_order': _day0.weekday - 1,
    'estimated_minutes': 45,
    'exercises': [
      {'exercise_instance_id': 'ex-1', 'name': 'Back Squat', 'sets': 3, 'reps': 8,
        'weight_kg': 60, 'rest_seconds': 90},
    ],
  });
  await svc.assignProgram(program['id'] as String, clientC);
  await backend.turn(client);
  final workouts = await client.read(assignedWorkoutsProvider.future);
  final manager = WorkoutSessionManager(SupabaseWorkoutSessionStore());
  final s = await manager.startWorkout(userId: clientC, workout: workouts.single);
  await manager.completeSession(
      sessionId: s.id, durationSeconds: 1500, idleSeconds: 0, caloriesBurned: 0);
  await settle();
}

/// The routes J13 names (walkthrough §13). WHICH plan and feature name gate
/// each one is not written here: [_routerGates] reads it from the app's real
/// router, so a gate removed from app_router.dart fails J13.
const _j13Routes = [
  '/messages', '/chat', '/appointments', '/book-call', '/action-items',
  '/ai-coach',
];

const _allOpen = ['open', 'open', 'open', 'open', 'open', 'open'];
const _allLocked = [
  'paywall', 'paywall', 'paywall', 'paywall', 'paywall', 'paywall'
];

/// The [PaywallGate] the REAL router (`routerProvider`, app_router.dart)
/// builds for each of [paths]: every route it registers (shell children
/// included) is walked, and each path's own builder is called. A path that is
/// not registered, registered twice, or built without a gate fails here.
///
/// Why the builder and not a navigation: going to /messages mounts the whole
/// shell and the real screens (bottom nav, inbox, booking, AI chat), which
/// read tables this fake does not model (it would answer them 501). The
/// builder is exactly what the router puts on screen for the path; the gate it
/// returns is then mounted below with the plan and name it carries.
Future<Map<String, PaywallGate>> _routerGates(
    WidgetTester tester, List<String> paths) async {
  // The route table is taken and the container (which disposes the router)
  // thrown away at once, with no await in between: the router's auth listener
  // must not run in this throwaway container.
  final c = ProviderContainer();
  final config = c.read(routerProvider).configuration;
  final byPath = <String, List<GoRoute>>{};
  void walk(List<RouteBase> routes) {
    for (final r in routes) {
      if (r is GoRoute) (byPath[r.path] ??= []).add(r);
      walk(r.routes);
    }
  }

  walk(config.routes);
  c.dispose();
  final built = <String, Widget?>{};
  await tester.pumpWidget(Builder(builder: (context) {
    for (final p in paths) {
      final found = byPath[p] ?? const [];
      final builder = found.length == 1 ? found.single.builder : null;
      built[p] = builder?.call(
          context,
          GoRouterState(config,
              uri: Uri.parse(p),
              matchedLocation: p,
              path: p,
              fullPath: p,
              pathParameters: const {},
              pageKey: ValueKey<String>(p)));
    }
    return const SizedBox();
  }));
  final gates = <String, PaywallGate>{};
  for (final p in paths) {
    expect(byPath[p], hasLength(1),
        reason: 'app_router.dart registers $p exactly once');
    final w = built[p];
    expect(w, isA<PaywallGate>(),
        reason: 'app_router.dart builds $p behind a PaywallGate (J13: the '
            'route is refused without coaching); it built ${w.runtimeType}');
    gates[p] = w! as PaywallGate;
  }
  return gates;
}

/// What the client sees on each of [routes], gated as the real router gates
/// it ([_routerGates]): the feature, or the paywall's line. The gated screen
/// itself is stood in for by a marker (see [_routerGates] for why).
Future<List<String>> _gates(WidgetTester tester, ProviderContainer c,
    [List<String> routes = _j13Routes]) async {
  final gates = await _routerGates(tester, routes);
  final seen = <String>[];
  for (final route in routes) {
    final plan = gates[route]!.required;
    final feature = gates[route]!.featureName;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: PaywallGate(
            required: plan,
            featureName: feature,
            child: Scaffold(body: Text('OPEN $route'))),
      ),
    ));
    await tester.pumpAndSettle();
    final open = find.text('OPEN $route').evaluate().isNotEmpty;
    final locked = find
        .text('$feature is a ${plan.label} feature')
        .evaluate()
        .isNotEmpty;
    expect(open != locked, isTrue, reason: '$route shows exactly one state');
    seen.add(open ? 'open' : 'paywall');
  }
  return seen;
}

Future<void> _mountCoachCard(WidgetTester tester, ProviderContainer c) async {
  await tester.pumpWidget(UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
            child: MyCoachSection(onCoachCancelled: () {})),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

/// Profile's Cancel Coach → reason → confirm, until [done] is on screen.
/// `functions.invoke` (the paid path) answers only in real async, so real
/// time is let pass in small steps, bounded by wall-clock time (20 s) rather
/// than a step count, so a loaded machine gets the same allowance.
Future<void> _cancelFromCard(WidgetTester tester, Finder done) async {
  await tester.tap(find.text('Cancel Coach'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Not a good fit'));
  await tester.pump();
  await tester.tap(find.text('Cancel Coach').last);
  final waited = Stopwatch()..start();
  while (done.evaluate().isEmpty && waited.elapsed < const Duration(seconds: 20)) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    backend = CnBackend();
    await initCnSupabase(backend);
  });

  setUp(() async {
    _day0 = await awayFromLocalMidnight();
    backend.reset();
    backend
      ..seedProfile(coachA, first: 'Avery', last: 'Stone', role: 'coach')
      ..seedProfile(clientC, first: 'Cara', last: 'Lane', role: 'client');
  });

  tearDown(() {
    for (final d in _devices) {
      d.dispose();
    }
    _devices.clear();
    expect(backend.unsupported, isEmpty,
        reason: 'the fake answered a request it does not emulate');
  });

  testWidgets(
      'J12 → J13 (unpaid): Cancel Coach locks coaching at once, the coach is '
      'told, history stays', (tester) async {
    final coach = _device(coachA);
    final client = _device(clientC);
    await tester.runAsync(() => _coachedAndTrained(coach, client));

    // CoachA's dashboard is open: ClientC on the roster, one workout.
    await tester.runAsync(() async {
      await backend.turn(coach);
      coach
        ..open(coachClientsProvider)
        ..open(clientWorkoutLogsProvider);
      expect([for (final c in await coach.read(coachClientsProvider.future)) c['id']],
          [clientC]);
      expect(await coach.read(clientWorkoutLogsProvider.future), hasLength(1));
      await backend.turn(client);
    });

    // ClientC's app: the plan and coach list are held by open screens.
    client
      ..open(clientPlanProvider)
      ..open(myCoachesProvider)
      ..open(currentUserProfileProvider)
      ..open(workoutHistoryProvider);

    // J13 premise · coached: every coach-gated route is open.
    expect(await _gates(tester, client.container), _allOpen);

    // J12 · Profile's coach card names CoachA; Cancel Coach → reason → confirm.
    await _mountCoachCard(tester, client.container);
    expect(find.text('Coach Avery Stone'), findsOneWidget);
    await _cancelFromCard(
        tester, find.text('Coaching ended. Your coach has been notified.'));

    final rel = backend.rows('coach_client_relationships').single;
    expect(rel['status'], 'cancelled');
    expect(rel['cancelled_by'], 'client');
    expect(rel['cancel_reason'], 'Not a good fit');
    expect(rel['cancelled_at'], endsWith('Z'));
    expect(find.text('Coaching ended. Your coach has been notified.'), findsOneWidget);
    // The coach card clears.
    expect(find.text('Coach Avery Stone'), findsNothing);
    expect(find.text('No coach assigned yet'), findsOneWidget);

    // J12 "coaching features lock immediately" (#162): the open app re-read
    // the plan and the coach list once, with no restart.
    expect(backend.calls.where((c) => c == 'RPC client_plan:$clientC').length, 2);
    expect(client.container.read(clientPlanProvider).value, ClientPlan.free);
    expect(client.container.read(myCoachesProvider).value, isEmpty);
    // J13 · every coach-gated route now shows the paywall, AI Coach and
    // chat included.
    expect(await _gates(tester, client.container), _allLocked);

    // J12 · ClientC's program history stays visible to ClientC: the open
    // History still shows it, and...
    await tester.runAsync(() async {
      expect(
          [
            for (final h in await client.read(workoutHistoryProvider.future))
              h['workout_title']
          ],
          ['Lower body A']);
      // ...STAND-IN (reopening History after a relaunch): a fresh read, which
      // the server still answers for ClientC.
      client.container.invalidate(workoutHistoryProvider);
      final history = await client.read(workoutHistoryProvider.future);
      expect([for (final h in history) h['workout_title']], ['Lower body A']);
    });

    // J12 · CoachA is notified, and the open roster drops ClientC (live);
    // the dashboard no longer reads ClientC's workouts.
    await tester.runAsync(() async {
      final told = await backend.turn(coach);
      expect([for (final n in told) n['type']], ['coaching_ended']);
      expect(told.single['title'], 'A client ended coaching');
      expect(told.single['body'], 'Cara Lane has stopped working with you.');
      expect(await coach.read(coachClientsProvider.future), isEmpty);
      // STAND-IN (pull to refresh, coach_dashboard_screen.dart:1142-1148):
      // the week's workouts tick on workout_sessions only, so the open
      // dashboard re-reads them on a pull or a reopen; then ClientC's are no
      // longer read.
      coach.container.invalidate(clientWorkoutLogsProvider);
      expect(await coach.read(clientWorkoutLogsProvider.future), isEmpty);
      // A second end from a stale card: refused, nobody notified again.
      await backend.turn(client);
      await expectLater(
          CoachRelationshipService().cancelCoach(coachA, null, null),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              'No active coaching with this coach — nothing was changed.')));
      expect(backend.rows('notifications', {'type': 'coaching_ended'}), hasLength(1));
    });
  });

  testWidgets(
      'J12 paid path (decision 2): cancelled at period end, coaching continues '
      'until then', (tester) async {
    // Decision 2 (2026-11-15) is decided; `cancel-subscription` is stood in
    // for here because it is not deployed to QA (Stripe test mode pending).
    final coach = _device(coachA);
    final client = _device(clientC);
    await tester.runAsync(() => _coachedAndTrained(coach, client));
    final periodEnd = DateTime.utc(2027, 1, 20, 12);
    backend.table('subscriptions').add({
      'id': 'sub-1',
      'user_id': clientC,
      'coach_id': coachA,
      'kind': 'package_monthly',
      'status': 'active',
      'current_period_end': periodEnd.toIso8601String(),
    });
    final asked = <Map>[];
    backend.functions['cancel-subscription'] = (who, body) {
      asked.add({'who': who, ...body});
      return {'ok': true, 'endsAt': periodEnd.toIso8601String()};
    };
    client
      ..open(clientPlanProvider)
      ..open(myCoachesProvider)
      ..open(currentUserProfileProvider)
      ..open(assignedCoachProvider);

    final local = periodEnd.toLocal();
    const m = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep',
      'Oct', 'Nov', 'Dec'];
    final said = find.text('Your coaching continues until ${m[local.month - 1]} '
        '${local.day}, the end of the period you have paid for, then ends. '
        'Your coach has been notified.');

    await _mountCoachCard(tester, client.container);
    expect(find.text('Coach Avery Stone'), findsOneWidget);
    await _cancelFromCard(tester, said);

    expect(asked, [
      {'who': clientC, 'subscriptionId': 'sub-1'}
    ]);
    expect(backend.rows('coach_client_relationships').single['status'], 'active',
        reason: 'the webhook ends it when the paid period does');
    expect(said, findsOneWidget);
    expect(client.container.read(clientPlanProvider).value, ClientPlan.coachGuided,
        reason: 'coaching continues until the period ends');
    expect(await _gates(tester, client.container), _allOpen);
    // The coach's "ending at period end" notice is the function's own
    // (schedule_coaching_end, migration 245, unapplied): not mocked, not
    // asserted. The app itself sends no notice on this path.
  });

  testWidgets(
      'J13 · the AI Coach route is refused for a Free and a Self-Guided '
      'account, as the real router gates it', (tester) async {
    // Walkthrough §13: "the AI Coach screen is refused for a Free/Self-Guided
    // account". The plan is STATED to the fake (`statedPlans`): how QA's
    // client_plan() derives a Self-Guided plan is not modelled here; the
    // app's own plan read (client_plan RPC → clientPlanProvider) still runs.
    // NOT COVERED: the `ai-coach` function answering `plan_required` (#160
    // deploy, server-side; see the file header).
    final client = _device(clientC);
    await tester.runAsync(() => backend.turn(client));
    client
      ..open(clientPlanProvider)
      ..open(currentUserProfileProvider);

    // Free (no plan stated, no coach).
    expect(await _gates(tester, client.container, ['/ai-coach']), ['paywall']);
    expect(client.container.read(clientPlanProvider).value, ClientPlan.free);

    // Self-Guided.
    backend.statedPlans[clientC] = 'self_guided';
    client.container.invalidate(clientPlanProvider);
    expect(await _gates(tester, client.container, ['/ai-coach']), ['paywall']);
    expect(client.container.read(clientPlanProvider).value, ClientPlan.selfGuided,
        reason: 'premise: the app read the Self-Guided plan');

    // Control (the gate is not simply shut for everyone): an AI-guided plan
    // opens it, as the router's gate for /ai-coach requires.
    backend.statedPlans[clientC] = 'ai_guided';
    client.container.invalidate(clientPlanProvider);
    expect(await _gates(tester, client.container, ['/ai-coach']), ['open']);
    expect(client.container.read(clientPlanProvider).value, ClientPlan.aiGuided);
  });
}
