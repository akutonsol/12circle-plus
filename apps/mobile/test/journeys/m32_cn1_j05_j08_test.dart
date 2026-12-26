// M32 CN-1 · journeys 5–8 walked by two actors over one shared fake backend.
//
// Sources: docs/WEEK1_ACCEPTANCE_WALKTHROUGH.md §5–§8 and
// docs/BETA_WEEK1_MANUAL_WALKTHROUGH.md steps 1–10 (the hand-built route).
// Harness: test/journeys/m32_cn1_backend.dart (read its header first).
//
// Each step names the actor, what they do through the app's own services and
// providers, and what each actor's app shows afterwards, with exact counts.
// A coach and a client each have their own app (a [Device]); neither app is
// re-read by the other actor signing in, so a "live" assertion is only met by
// the refresh the app itself performs when realtime / a notification arrives.
// Where a step instead stands in for a relaunch, a reopen or a manual pull,
// the comment says so ("STAND-IN"). Where the app's own refresh is a private
// closure in a screen not mounted here, a SOURCE PIN ([expectAppRefresh])
// holds it, and the comment says so.
//
// J5–J8 run against the app's providers, services and pure view functions
// (`homeSession`, `formatLoad`, `programWeekLabel`), not rendered screens.
// Each walkthrough step that is not asserted says why, at the step
// ("NOT COVERED: …").
//
// Not encoded here (open owner decisions or unapplied migrations):
//   * pending OD-13a / migration 193 — what a relationship the CLIENT
//     activates itself unlocks (J5 authorization check). Only the coach-
//     approved path is walked, and the plan is whatever `client_plan()`
//     answers on QA today.
//   * migration 185 / 196–197 — CoachB assigning to ClientC is refused by the
//     server only once 185 is applied; not asserted.
//   * OD-22 (points), OD-80 (system Back on the summary) — J8 asserts neither.

import 'package:circle_fitness/core/notifications/notification_watcher.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart'
    show currentUserProfileProvider;
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show pendingRequestsProvider, myAssignedProgramProvider;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart'
    show assignedCoachProvider, clientRelationshipProvider, myCoachesProvider;
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider, clientWorkoutLogsProvider;
import 'package:circle_fitness/features/home/domain/home_session_card.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/data/program_schedule.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart'
    show assignedWorkoutsProvider, workoutHistoryProvider;
import 'package:circle_fitness/features/workout/domain/workout_session_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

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

/// 135 lb, as the set row stores it (kg).
const _kgFor135lb = 61.23496995;

(int, int, int) _ymd(DateTime d) => (d.year, d.month, d.day);

/// J5 through the app: ClientC requests CoachA, CoachA approves. Used by the
/// later journeys to arrive at an active relationship the way the beta does.
Future<void> _activate(Device coach, Device client) async {
  await backend.turn(client);
  await CoachRelationshipService().requestCoach(coach.uid, message: 'Hi');
  await backend.turn(coach);
  final rel = backend.rows('coach_client_relationships',
      {'client_id': client.uid, 'coach_id': coach.uid}).single;
  await CoachRelationshipService()
      .approveRequest(rel['id'] as String, client.uid, expectedUid: coach.uid);
  await settle();
}

/// Walkthrough steps 1–2: CoachA builds a program with one training day on
/// today's weekday, two exercises (one with load and rest, one without).
///
/// NOT COVERED (step 2): the builder's exercise line — "3 × 10" for the blank
/// exercise, no "0kg" and no "s rest" (program_builder_screen.dart:615). The
/// builder screen is not mounted; the rows it saves are what is asserted.
/// NOT COVERED (J7): the exercise's form and steps from the library — the
/// exercise library is not modelled by this fake (a read of it is refused).
Future<String> _buildWeek1(Device coach, {String name = 'Beta week 1', String title = 'Lower body A'}) async {
  await backend.turn(coach);
  final svc = CoachProgramService();
  final program = await svc.createProgram({'name': name, 'duration_weeks': 4});
  await svc.addWorkoutToProgram(program['id'] as String, {
    'title': title,
    'week_number': 1,
    'day_of_week': _days[_day0.weekday - 1],
    'sort_order': _day0.weekday - 1,
    'estimated_minutes': 45,
    'exercises': [
      {
        'exercise_instance_id': 'ex-squat',
        'name': 'Back Squat',
        'sets': 3,
        'reps': 8,
        'weight_kg': _kgFor135lb,
        'rest_seconds': 90,
      },
      {
        'exercise_instance_id': 'ex-plank',
        'name': 'Plank',
        'sets': 3,
        'reps': 10,
        'weight_kg': null,
        'rest_seconds': null,
      },
    ],
  });
  return program['id'] as String;
}

/// Lets a pushed realtime change, the watcher's reads and the reads it
/// invalidates run (widget test).
Future<void> _deliver(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.runAsync(settle);
    await tester.pump(const Duration(milliseconds: 100));
  }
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
      ..seedProfile(coachB, first: 'Blake', last: 'Reyes', role: 'coach')
      ..seedProfile(clientC, first: 'Cara', last: 'Lane', role: 'client')
      ..seedProfile(clientD,
          first: 'Dev', last: 'Moss', role: 'client', unitPreference: 'metric');
  });

  tearDown(() {
    for (final d in _devices) {
      d.dispose();
    }
    _devices.clear();
    expect(backend.unsupported, isEmpty,
        reason: 'the fake answered a request it does not emulate');
  });

  // ── J5 ────────────────────────────────────────────────────────────────────
  //
  // pendingCoachProvider is not asserted anywhere in J5: no widget watches it
  // (only notification_watcher.dart invalidates it). The marketplace card's
  // "Pending" badge reads `_myRelationshipStatusProvider`, private to
  // coach_marketplace_screen.dart:78-96 and re-read by the screen's own
  // `_requestCoach` (:308-313).
  // NOT COVERED: the marketplace card's badge itself — the marketplace
  // screen is not mounted. What that provider reads (the client's row, status
  // pending, initiated by the client) is asserted at step 3.
  test('J5 relationship activation: request → approve → the client sees it live',
      () async {
    final coach = _device(coachA);
    final client = _device(clientC);

    // Step 1 · ClientC, before asking: no coach, Free.
    await backend.turn(client);
    client
      ..open(clientPlanProvider)
      ..open(assignedCoachProvider)
      ..open(myCoachesProvider)
      ..open(clientRelationshipProvider);
    expect(await client.read(clientPlanProvider.future), ClientPlan.free);
    expect(await client.read(assignedCoachProvider.future), isNull);
    expect(await client.read(myCoachesProvider.future), isEmpty);

    // Step 2 · CoachA has the dashboard's Requests tab open: empty.
    await backend.turn(coach);
    coach
      ..open(pendingRequestsProvider)
      ..open(coachClientsProvider);
    expect(await coach.read(pendingRequestsProvider.future), isEmpty);
    expect(await coach.read(coachClientsProvider.future), isEmpty);

    // Step 3 · ClientC requests CoachA (marketplace "Request"): the row the
    // card's status read returns (client_id, status in active|pending).
    await backend.turn(client);
    await CoachRelationshipService().requestCoach(coachA, message: 'Hi');
    final rel = backend.rows('coach_client_relationships').single;
    expect(rel['status'], 'pending');
    expect(rel['initiated_by'], 'client');
    expect(rel['client_id'], clientC);
    expect(rel['pending_at'], endsWith('Z'));

    // Step 4 · CoachA, without reopening: the request arrives (ticker) and
    // the coach is told (one notification).
    final toCoach = await backend.turn(coach);
    expect([for (final n in toCoach) n['type']], ['coach_request']);
    final requests = await coach.read(pendingRequestsProvider.future);
    expect(requests, hasLength(1));
    expect(requests.single['client_id'], clientC);
    expect((requests.single['profile'] as Map)['first_name'], 'Cara',
        reason: 'the requester is named from public_profiles (P0-FL-38)');
    expect((requests.single['profile'] as Map).containsKey('email'), isFalse);

    // Step 5 · CoachA approves.
    await CoachRelationshipService()
        .approveRequest(requests.single['id'] as String, clientC,
            expectedUid: coachA);
    await settle();
    expect(backend.rows('coach_client_relationships').single['status'], 'active');
    // Realtime echoes the coach's own write back to the coach's app.
    coach.deliverTicks();
    await settle();
    expect(await coach.read(pendingRequestsProvider.future), isEmpty,
        reason: 'the ticker re-read the open Requests tab');
    final roster = await coach.read(coachClientsProvider.future);
    expect([for (final c in roster) c['id']], [clientC]);

    // Step 6 · ClientC's app, still open. Signed in again as ClientC but with
    // nothing delivered yet, it still shows what it held.
    await backend.signIn(clientC);
    expect(await client.read(clientPlanProvider.future), ClientPlan.free,
        reason: 'premise: nothing re-reads the plan on its own');
    expect(await client.read(assignedCoachProvider.future), isNull);

    // ...then the approval notification arrives, and the app re-reads. (Here
    // handed to refreshForNotification directly; the watcher-stream test
    // below delivers the same row through the real NotificationWatcher.)
    final arrived = client.deliverNotifications();
    await settle();
    expect([for (final n in arrived) n['type']], ['request_approved']);
    expect(arrived.single['title'], 'Coach Request Approved');
    // Home's coach card (home_screen.dart:1389).
    expect((await client.read(assignedCoachProvider.future))?['id'], coachA,
        reason: 'J5: after approval the client sees the coach with no restart');
    // Messaging's coach list (messaging_screen.dart:200).
    final coaches = await client.read(myCoachesProvider.future);
    expect([for (final c in coaches) c['coach_id']], [coachA]);
    // No widget watches clientRelationshipProvider; asserted only as the
    // watcher's refresh target.
    expect((await client.read(clientRelationshipProvider.future))?['status'],
        'active');
    // Coaching features unlock: QA's `client_plan()` answers coach_guided for
    // an active relationship; the app re-read it on the approval. (What a
    // client-activated relationship gives is pending OD-13a / 193.)
    expect(await client.read(clientPlanProvider.future), ClientPlan.coachGuided);
    expect(
        backend.calls.where((c) => c == 'RPC client_plan:$clientC').length, 2,
        reason: 'read once on open, once on the approval — no other re-read');
  });

  testWidgets(
      'J5 through the real NotificationWatcher stream: history primed, the '
      'approval pushed live, the next account primed separately',
      (tester) async {
    final client = _device(clientC);
    late SupabaseClient coachPhone;
    int plansAs(String uid) =>
        backend.calls.where((c) => c == 'RPC client_plan:$uid').length;
    int feedReads(String uid) =>
        backend.calls.where((c) => c == 'GET notifications:$uid').length;

    await tester.runAsync(() async {
      // History already in each account's feed (server-written seeds).
      backend
        ..serverInsert('notifications', {
          'recipient_id': clientC, 'type': 'request_approved',
          'title': 'Coach Request Approved', 'body': 'earlier', 'read': true,
        })
        ..serverInsert('notifications', {
          'recipient_id': clientD, 'type': 'request_approved',
          'title': 'Coach Request Approved', 'body': 'earlier', 'read': true,
        });
      await backend.signIn(clientC);
      client
        ..open(clientPlanProvider)
        ..open(assignedCoachProvider);
      expect(await client.read(clientPlanProvider.future), ClientPlan.free);
      expect(await client.read(assignedCoachProvider.future), isNull);
      await CoachRelationshipService().requestCoach(coachA, message: 'Hi');
      // CoachA's own phone: the singleton session stays ClientC's.
      coachPhone = otherPhone(backend, coachA);
    });
    expect(plansAs(clientC), 1);

    try {
      // ClientC's app shell mounts the watcher: one feed read, which primes.
      await tester.pumpWidget(UncontrolledProviderScope(
        container: client.container,
        child: const MaterialApp(home: NotificationWatcher(child: SizedBox())),
      ));
      await _deliver(tester);
      expect(feedReads(clientC), 1, reason: 'premise: the watcher read the feed');
      expect(
          [for (final f in backend.realtime.joined.values.expand((f) => f)) f['filter']],
          contains('recipient_id=eq.$clientC'),
          reason: 'premise: the watcher joined its realtime channel');
      expect(plansAs(clientC), 1,
          reason: 'the earlier approval is history: primed, not replayed');

      // CoachA approves on their phone. These are approveRequest's two
      // requests (coach_relationship_service.dart:161-177), sent as CoachA
      // through the same policies; the first J5 test drives approveRequest
      // itself. The notification INSERT reaches ClientC's channel.
      await tester.runAsync(() async {
        final rel = backend.rows('coach_client_relationships').single;
        final rows = await coachPhone
            .from('coach_client_relationships')
            .update({
              'status': 'active',
              'activated_at': DateTime.now().toUtc().toIso8601String(),
            })
            .eq('id', rel['id'] as String)
            .eq('status', 'pending')
            .select('id');
        expect(rows, hasLength(1));
        await coachPhone.from('notifications').insert({
          'recipient_id': clientC,
          'type': 'request_approved',
          'title': 'Coach Request Approved',
          'body': 'Your coach has accepted your request. You can now start '
              'working together!',
          'read': false,
        });
      });
      await _deliver(tester);
      expect(backend.realtime.pushed.map((p) => p.$2), [clientC],
          reason: 'pushed once, to ClientC only');
      expect(plansAs(clientC), 2,
          reason: 'the watcher re-read the plan on the pushed row, once');
      await tester.runAsync(() async {
        expect(await client.read(clientPlanProvider.future),
            ClientPlan.coachGuided);
        expect((await client.read(assignedCoachProvider.future))?['id'], coachA);
      });

      // ClientD signs in on this phone: the watcher follows, and ClientD's
      // feed is read and primed — ClientD's earlier approval is not replayed.
      await tester.runAsync(() => backend.signIn(clientD));
      await _deliver(tester);
      expect(feedReads(clientD), 1, reason: "premise: ClientD's feed was read");
      expect(plansAs(clientD), 0, reason: "ClientD's history is primed");

      // A new row for ClientC now reaches nobody on this phone (ClientC's
      // channel was left; the server filters by recipient).
      await tester.runAsync(() async {
        backend.serverInsert('notifications', {
          'recipient_id': clientC, 'type': 'request_approved',
          'title': 'Coach Request Approved', 'body': 'later', 'read': false,
        });
      });
      await _deliver(tester);
      expect(plansAs(clientD) + plansAs(clientC), 2,
          reason: "ClientC's row is not ClientD's to act on");

      // One for ClientD is acted on, once. (A server-written stand-in for
      // some coach approving ClientD.)
      await tester.runAsync(() async {
        backend.serverInsert('notifications', {
          'recipient_id': clientD, 'type': 'request_approved',
          'title': 'Coach Request Approved', 'body': 'now', 'read': false,
        });
      });
      await _deliver(tester);
      expect(plansAs(clientD), 1);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await Supabase.instance.client.removeAllChannels();
      await Supabase.instance.client.realtime.disconnect();
      await tester.runAsync(() => coachPhone.dispose());
      await tester.pump(const Duration(minutes: 2));
    }
  });

  test('J5 failure case: the coach declines → the client is told, can ask again',
      () async {
    final coach = _device(coachA);
    final client = _device(clientD);

    await backend.turn(client);
    await CoachRelationshipService().requestCoach(coachA);
    // First read after the request (no refresh involved).
    client.open(clientRelationshipProvider);
    expect((await client.read(clientRelationshipProvider.future))?['status'],
        'pending');

    await backend.turn(coach);
    coach.open(pendingRequestsProvider);
    final req = (await coach.read(pendingRequestsProvider.future)).single;
    await CoachRelationshipService()
        .declineRequest(req['id'] as String, clientD, expectedUid: coachA);
    await settle();
    coach.deliverTicks(); // realtime echoes the coach's own write
    await settle();
    expect(await coach.read(pendingRequestsProvider.future), isEmpty);
    expect(await coach.read(coachClientsProvider.future), isEmpty);

    // ClientD is told, and the app re-reads the relationship.
    final arrived = await backend.turn(client);
    expect([for (final n in arrived) n['type']], ['request_declined']);
    expect(arrived.single['title'], 'Coach Request Update');
    expect((await client.read(clientRelationshipProvider.future))?['status'],
        'rejected');
    expect(backend.rows('coach_client_relationships').single['status'],
        'rejected');

    // "Request again possible": the same row goes back to pending, no second.
    await CoachRelationshipService().requestCoach(coachA);
    expect(backend.rows('coach_client_relationships'), hasLength(1));
    expect(backend.rows('coach_client_relationships').single['status'], 'pending');
    await backend.turn(coach);
    expect(await coach.read(pendingRequestsProvider.future), hasLength(1));
  });

  test('J5 refusals: an answered request, or another coach, changes nothing',
      () async {
    final a = _device(coachA);
    final b = _device(coachB);
    final client = _device(clientC);
    await _activate(a, client);
    final rel = backend.rows('coach_client_relationships').single;
    final notesBefore = backend.rows('notifications').length;

    // CoachA approves it a second time (a stale Requests tab): refused.
    await backend.turn(a);
    await expectLater(
        CoachRelationshipService()
            .approveRequest(rel['id'] as String, clientC, expectedUid: coachA),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            'That request is no longer pending — nothing was changed.')));

    // CoachB (no relationship) cannot answer ClientC's row: RLS hides it.
    await backend.turn(b);
    b.open(pendingRequestsProvider);
    expect(await b.read(pendingRequestsProvider.future), isEmpty);
    await expectLater(
        CoachRelationshipService()
            .declineRequest(rel['id'] as String, clientC, expectedUid: coachB),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            'That request is no longer pending — nothing was changed.')));
    expect(backend.rows('coach_client_relationships').single['status'], 'active');
    expect(backend.rows('notifications'), hasLength(notesBefore),
        reason: 'a refused answer notifies nobody');
  });

  // ── J6 ────────────────────────────────────────────────────────────────────
  test('J6 program assignment: assigned live to the right client only',
      () async {
    final coach = _device(coachA);
    final other = _device(coachB);
    final client = _device(clientC);
    final bystander = _device(clientD);
    await _activate(coach, client);

    // ClientC's Home is open before anything is assigned: nothing for today.
    await backend.turn(client);
    client
      ..open(assignedWorkoutsProvider)
      ..open(myAssignedProgramProvider);
    expect(await client.read(assignedWorkoutsProvider.future), isEmpty);
    final before = homeSession(AsyncData(await client.read(assignedWorkoutsProvider.future)));
    expect(before.title, isNull);
    expect(before.canBegin, isFalse);

    // Walkthrough 1–2 · CoachA builds week 1.
    final programId = await _buildWeek1(coach);
    coach.open(coachClientsProvider);
    expect((await coach.read(coachClientsProvider.future)).single['program_name'],
        isNull);

    // Authorization check · each coach's assign sheet lists only their own
    // programs (RLS on workout_programs).
    expect([for (final p in await CoachProgramService().getMyPrograms()) p['id']],
        [programId]);
    await backend.turn(other);
    expect(await CoachProgramService().getMyPrograms(), isEmpty);
    // CoachB assigning to ClientC: refused server-side only after migration
    // 185 (not on QA) — pending 185, not asserted.

    // Walkthrough 4 · CoachA assigns it.
    await backend.turn(coach);
    await CoachProgramService().assignProgram(programId, clientC);
    await settle();
    final asg = backend.rows('workout_program_assignments').single;
    expect(asg['status'], 'active');
    expect(asg['client_id'], clientC);
    expect(asg['coach_id'], coachA);
    // Walkthrough 4 · the client page's "Week 1 of N": the label function
    // that page uses (client_detail_screen.dart:534), over the row as stored
    // with its program's length. The page itself is not mounted.
    expect(
        programWeekLabel({
          ...asg,
          'workout_programs': {'duration_weeks': 4},
        }, now: _day0),
        'Week 1 of 4');
    // NOT COVERED (walkthrough 4): the "Program assigned!" message
    // (client_detail_screen.dart:2538) — the client page is not mounted.
    //
    // STAND-IN (pull to refresh): the roster ticks on relationships only, and
    // the assign sheet re-reads the client page (client_detail_screen.dart
    // :2520), not the roster. The coach pulls the dashboard to refresh
    // (coach_dashboard_screen.dart:1142-1148 invalidates this provider); that
    // pull is what this invalidation stands for.
    coach.container.invalidate(coachClientsProvider);
    expect((await coach.read(coachClientsProvider.future)).single['program_name'],
        'Beta week 1');

    // Walkthrough 5–6 · ClientC's app, still open: held until the
    // notification arrives, then Home's Today card offers the workout.
    await backend.signIn(clientC);
    expect(await client.read(assignedWorkoutsProvider.future), isEmpty,
        reason: 'premise: held until the notification');
    final arrived = client.deliverNotifications();
    await settle();
    expect([for (final n in arrived) n['type']], ['program_assigned']);
    expect(arrived.single['title'], 'New Workout Program');
    final workouts = await client.read(assignedWorkoutsProvider.future);
    expect(workouts, hasLength(1));
    final card = homeSession(AsyncData(workouts));
    expect(card.title, 'Lower body A');
    expect(card.canBegin, isTrue);
    expect(homeSessionBadges(card.workout), ['45 min', '2 exercises']);
    expect(card.title, isNot('Full Body Strength'));
    expect((await client.read(myAssignedProgramProvider.future))?['program_id'],
        programId);
    // NOT COVERED (walkthrough 6): the "TODAY · ASSIGNED BY YOUR COACH" line
    // and the absence of calories — Home's widget is not mounted; the card's
    // data (`homeSession`) is what is asserted.

    // Walkthrough 7 · the training day is dated today and not done. Clock-
    // safe: the day the coach chose is the weekday of the date the app gives
    // it, and that date is the local date this test runs on.
    final day = workouts.single;
    expect(_days[day.scheduledDate!.weekday - 1], _days[_day0.weekday - 1]);
    expect(_ymd(day.scheduledDate!), _ymd(_day0));
    expect(day.isCompleted, isFalse);
    expect([for (final e in day.exercises) e.exercise.name], ['Back Squat', 'Plank']);
    // NOT COVERED (walkthrough 7): the Workouts tab's THIS WEEK list and its
    // "Now" chip (train_hub_screen.dart:302) — the tab is not mounted.

    // The right client only: ClientD has nothing, and no notification.
    await backend.turn(bystander);
    bystander.open(assignedWorkoutsProvider);
    expect(await bystander.read(assignedWorkoutsProvider.future), isEmpty);
    expect(backend.rows('notifications', {'recipient_id': clientD}), isEmpty);
  });

  test('J6 re-assign (walkthrough 11): the client sees only the new program',
      () async {
    final coach = _device(coachA);
    final client = _device(clientC);
    await _activate(coach, client);
    final first = await _buildWeek1(coach);
    await CoachProgramService().assignProgram(first, clientC);
    final second = await _buildWeek1(coach, name: 'Beta week 1b', title: 'Upper body A');
    await CoachProgramService().assignProgram(second, clientC);
    await settle();
    expect(
        [for (final a in backend.rows('workout_program_assignments')) a['status']],
        ['replaced', 'active']);

    await backend.turn(client);
    client.open(assignedWorkoutsProvider);
    final workouts = await client.read(assignedWorkoutsProvider.future);
    expect([for (final w in workouts) w.title], ['Upper body A']);
    expect(homeSession(AsyncData(workouts)).title, 'Upper body A');

    await backend.turn(coach);
    coach.open(coachClientsProvider);
    expect((await coach.read(coachClientsProvider.future)).single['program_name'],
        'Beta week 1b');
  });

  // ── J7 + J8 ───────────────────────────────────────────────────────────────
  test('J7–J8 execution and completion: both sides agree, coach sees it live',
      () async {
    final coach = _device(coachA);
    final client = _device(clientC);
    await _activate(coach, client);
    final programId = await _buildWeek1(coach);
    await CoachProgramService().assignProgram(programId, clientC);

    // CoachA's dashboard is open on this week's workouts: none yet.
    coach.open(clientWorkoutLogsProvider);
    expect(await coach.read(clientWorkoutLogsProvider.future), isEmpty);

    // J7 · ClientC begins today's session.
    await backend.turn(client);
    client
      ..open(assignedWorkoutsProvider)
      ..open(workoutHistoryProvider)
      ..open(currentUserProfileProvider);
    final workout = homeSession(AsyncData(await client.read(assignedWorkoutsProvider.future))).workout!;
    final manager = WorkoutSessionManager(SupabaseWorkoutSessionStore());
    expect(await manager.activeSession(clientC), isNull,
        reason: 'no resume banner before a session is left in progress');
    final session = await manager.startWorkout(userId: clientC, workout: workout);
    expect(backend.rows('workout_sessions').single['status'], 'in_progress');
    expect((await manager.activeSession(clientC))?.id, session.id,
        reason: 'a session left in progress is what the resume banner offers');

    // Log one set of the loaded exercise at the prescribed 135 lb.
    final squat = workout.exercises.firstWhere((e) => e.exercise.name == 'Back Squat');
    final WorkoutSet set1 = squat.sets.first;
    await WorkoutService(owner: clientC).saveSetLog(
      sessionId: session.id,
      exerciseName: 'Back Squat',
      exerciseInstanceId: squat.instanceId,
      setId: set1.id,
      setNumber: set1.setNumber,
      reps: 8,
      weightKg: _kgFor135lb,
      completed: true,
    );
    final log = backend.rows('workout_set_logs').single;
    expect(log['user_id'], clientC);
    expect(log['completed'], isTrue);
    // Units: the profile is imperial, so the load reads "135 lb" — never
    // "61.23496995kg".
    await client.read(currentUserProfileProvider.future);
    final metric = client.container.read(memberPrefersMetricProvider);
    expect(metric, isFalse);
    expect(formatLoad(log['weight_kg'] as num, metric: metric), '135 lb');

    // J8 · finish.
    await manager.completeSession(
        sessionId: session.id,
        durationSeconds: 1800,
        idleSeconds: 0,
        caloriesBurned: 0);
    final done = backend.rows('workout_sessions').single;
    expect(done['status'], 'completed');
    expect(done['completed_at'], endsWith('Z'));
    expect(await manager.activeSession(clientC), isNull,
        reason: 'nothing left to resume');
    // NOT COVERED (J8): the summary screen — the Zone and its summary are
    // not mounted. "A PR appears only from confirmed sets": PR detection is
    // the server's (detect_pr_on_set_log, 056, timing 129:130-133) and is not
    // emulated by this fake.

    // The client closes the summary. SOURCE PIN: the Zone's own refresh is
    // `_refreshWhatAFinishChanged`, a private function of
    // active_workout_screen.dart run on a finish that saved; the Zone is not
    // mounted here, so the pin below is what fails if that refresh is lost.
    // The same two invalidations are then applied so what the server now
    // says can be read: the day is DONE, Home offers nothing, and history has
    // it under today's LOCAL date.
    const zone = 'lib/features/workout/presentation/active_workout_screen.dart';
    expectAppRefresh(zone, 'if (!mayFinishWorkout(outcome))', const [],
        via: 'refreshForAccount(app, _owner, _refreshWhatAFinishChanged)');
    expectAppRefresh(zone, 'void _refreshWhatAFinishChanged(ProviderContainer live)',
        const ['assignedWorkoutsProvider', 'workoutHistoryProvider'],
        via: '{');
    client.container
      ..invalidate(assignedWorkoutsProvider)
      ..invalidate(workoutHistoryProvider);
    final after = await client.read(assignedWorkoutsProvider.future);
    expect(after.single.isCompleted, isTrue);
    expect(homeSession(AsyncData(after)).canBegin, isFalse);
    expect(homeSession(AsyncData(after)).title, isNull);
    final history = await client.read(workoutHistoryProvider.future);
    expect(history, hasLength(1));
    final local = DateTime.parse(history.single['completed_at'] as String).toLocal();
    expect(_ymd(local), _ymd(_day0));

    // notify_on_workout_complete (004/026, emulated): ClientC is told...
    expect(
        [
          for (final n in backend.rows('notifications', {'recipient_id': clientC}))
            if (n['type'] == 'workout') (n['title'], n['body'])
        ],
        [
          ('Workout complete! 💪',
              'Great work finishing your session. Keep that momentum going!')
        ]);

    // CoachA's open dashboard: before realtime delivers, still none (held).
    await backend.signIn(coachA);
    expect(await coach.read(clientWorkoutLogsProvider.future), isEmpty,
        reason: 'premise: held until realtime delivers');
    // The trigger's `client_workout` row arrives first: the app has no
    // refresh for it (refreshForNotification has no such case), so it is no
    // second path to the dashboard...
    final told = coach.deliverNotifications();
    await settle();
    expect([for (final n in told) (n['type'], n['title'], n['body'])], [
      ('client_workout', 'Cara Lane completed a workout',
          'Cara Lane just finished a session.')
    ]);
    expect(await coach.read(clientWorkoutLogsProvider.future), isEmpty,
        reason: 'the client_workout notification re-reads nothing');
    // ...the workout_sessions tick is (#163) — no reopen.
    coach.deliverTicks();
    await settle();
    final logs = await coach.read(clientWorkoutLogsProvider.future);
    expect(logs, hasLength(1),
        reason: 'J8: the coach dashboard shows the completion without reopening');
    expect(logs.single['user_id'], clientC);
    // NOT COVERED (walkthrough 9–10): the coach's Activity card, Compliance's
    // Workouts/wk and the Progress tab's Last Workout / Total Logged — the
    // client page reads tables this fake does not model (photos, weights,
    // habits, daily_scores) and is not mounted.
  });

  test('J7 a metric member: the same stored load reads in kg', () async {
    // ClientD's profile is metric (seeded so). The stored kg is shown in kg,
    // rounded, never the raw 61.23496995.
    final client = _device(clientD);
    await backend.turn(client);
    client.open(currentUserProfileProvider);
    await client.read(currentUserProfileProvider.future);
    final metric = client.container.read(memberPrefersMetricProvider);
    expect(metric, isTrue);
    expect(formatLoad(_kgFor135lb, metric: metric), '61.2 kg');
  });
}
