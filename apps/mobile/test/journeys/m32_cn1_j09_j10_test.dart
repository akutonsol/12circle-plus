// M32 CN-1 · journeys 9–10 (weekly check-in → coach review) walked by two
// actors over one shared fake backend.
//
// Source: docs/WEEK1_ACCEPTANCE_WALKTHROUGH.md §9–§10.
// Harness: test/journeys/m32_cn1_backend.dart (read its header first). The
// coach's "New check-in" notification is the server's
// trg_notify_coach_on_checkin (004:137), which the fake emulates: it fires on
// INSERT only, and only when the row names a coach.
//
// The client's form and hub and the coach's review screen are not mounted:
// the steps run through WeeklyCheckinService and the providers those screens
// watch. Their own post-save refreshes are private closures, held by SOURCE
// PINS ([expectAppRefresh]); each says so at the step.
//
// Not encoded here:
//   * DEC 6 / PD8 follow-up (OD-11, E-CHK-09) — what resubmitting after a
//     review should do. The walkthrough says "record what happens, do not
//     judge it"; only the recorded, already-decided PD8 behaviour (a
//     reviewed week is done and is not rewritten) is asserted.
//   * OD-70 (reminders, 244) — not part of this run.

import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_known.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart'
    show coachSubmittedCheckinsProvider;
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart'
    show checkinHistoryProvider;
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show clientCheckinsProvider;
import 'package:flutter_test/flutter_test.dart';

import 'm32_cn1_backend.dart';

late CnBackend backend;
final _devices = <Device>[];

Device _device(String uid) {
  final d = Device(backend, uid);
  _devices.add(d);
  return d;
}

Future<void> _activate(Device coach, Device client) async {
  await backend.turn(client);
  await CoachRelationshipService().requestCoach(coach.uid);
  await backend.turn(coach);
  final rel = backend.rows('coach_client_relationships',
      {'client_id': client.uid, 'coach_id': coach.uid}).single;
  await CoachRelationshipService()
      .approveRequest(rel['id'] as String, client.uid, expectedUid: coach.uid);
  await settle();
}

/// The check-in form's submit (`CheckinFormScreen` → this call).
Future<({bool saved, bool notified})> _submit(String uid,
    {int mood = 4, int energy = 2, int stress = 4, String notes = 'Tough week'}) async {
  var notified = false;
  final saved = await WeeklyCheckinService().submitWeeklyCheckin(
      mood: mood,
      energy: energy,
      stress: stress,
      sleepHoursAvg: 6.5,
      notes: notes,
      expectedUid: uid,
      onSaved: (n) => notified = n);
  return (saved: saved, notified: notified);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    backend = CnBackend();
    await initCnSupabase(backend);
  });

  setUp(() async {
    // The check-in's week is the local week of "now": kept clear of midnight.
    await awayFromLocalMidnight();
    backend.reset();
    backend
      ..seedProfile(coachA, first: 'Avery', last: 'Stone', role: 'coach')
      ..seedProfile(coachB, first: 'Blake', last: 'Reyes', role: 'coach')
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

  test('J9 → J10: submitted, seen live by the coach, reviewed, seen by the client',
      () async {
    final coach = _device(coachA);
    final client = _device(clientC);
    await _activate(coach, client);

    // CoachA has Check-ins (the review queue) and the dashboard open: empty.
    await backend.turn(coach);
    coach
      ..open(coachSubmittedCheckinsProvider)
      ..open(clientCheckinsProvider);
    expect(await coach.read(coachSubmittedCheckinsProvider.future), isEmpty);
    expect(await coach.read(clientCheckinsProvider.future), isEmpty);

    // ClientC's check-in hub is open: this week not done, no history.
    await backend.turn(client);
    client.open(checkinHistoryProvider);
    expect(await WeeklyCheckinService().weekStatus(), CheckinKnown.notDone);
    expect(await client.read(checkinHistoryProvider.future), isEmpty);

    // J9 · the form says the coach will be told (one active coach, first row)
    // and submits: "submitted" only because it saved.
    expect(await WeeklyCheckinService().wouldNotifyCoach(expectedUid: clientC),
        isTrue);
    final out = await _submit(clientC);
    expect(out, (saved: true, notified: true));
    final row = backend.rows('weekly_checkins').single;
    expect(row['status'], 'submitted');
    expect(row['coach_id'], coachA);
    expect(row['energy_level'], 2);
    expect(row['submitted_at'], endsWith('Z'));
    expect(await WeeklyCheckinService().weekStatus(), CheckinKnown.done);
    // SOURCE PIN: after a save the form re-reads the hub's history itself
    // (daily_checkin_screen.dart, `refreshForAccount` after
    // submitWeeklyCheckin); the form is not mounted, so the pin is what fails
    // if that refresh is lost, and the same invalidation is applied here.
    expectAppRefresh(
        'lib/features/checkins/presentation/daily_checkin_screen.dart',
        'ok = await _weekly.submitWeeklyCheckin(',
        const ['checkinHistoryProvider']);
    client.container.invalidate(checkinHistoryProvider);
    final mine = await client.read(checkinHistoryProvider.future);
    expect(mine, hasLength(1));
    expect(mine.single.status, CheckinStatus.submitted);
    expect(mine.single.feedback, isNull);

    // J9 · CoachA, without reopening: held until delivery...
    await backend.signIn(coachA);
    expect(await coach.read(coachSubmittedCheckinsProvider.future), isEmpty,
        reason: 'premise: nothing re-reads the queue on its own');
    // ...then realtime and the trigger's notification arrive.
    coach.deliverTicks();
    await settle();
    final told = coach.deliverNotifications();
    await settle();
    expect([for (final n in told) n['type']], ['weekly_checkins']);
    // trg_notify_coach_on_checkin's text, as 004:154-157 builds it (no
    // weight and no derived compliance were saved: both NULL → '—').
    expect(row['weight_kg'], isNull);
    expect(row['compliance_percent'], isNull);
    expect(told.single['title'], 'Cara submitted Week ${row['week_number']} check-in');
    expect(told.single['body'], 'Weight: —kg | Energy: 2/5 | Compliance: —%');
    final queue = await coach.read(coachSubmittedCheckinsProvider.future);
    expect(queue, hasLength(1), reason: "J9: CoachA's queue shows it live");
    expect(queue.single['id'], row['id']);
    expect((queue.single['user_profiles'] as Map)['first_name'], 'Cara');
    final week = await coach.read(clientCheckinsProvider.future);
    expect(week, hasLength(1),
        reason: "J9: the open dashboard's Checked In shows it live (#163)");

    // J10 · CoachA replies.
    final ok = await WeeklyCheckinService().submitCoachFeedback(
        checkinId: row['id'] as String,
        message: 'Sleep first this week.',
        recommendations: const ['Lights out by 10:30'],
        coachName: 'Avery Stone');
    expect(ok, isTrue, reason: '"Feedback submitted" only when saved');
    final reviewed = backend.rows('weekly_checkins').single;
    expect(reviewed['status'], 'reviewed');
    expect(reviewed['reviewed_at'], endsWith('Z'));
    // SOURCE PIN: after a saved reply the review screen re-reads its queue
    // (coach_checkin_review_screen.dart, `refreshForAccount` after
    // submitCoachFeedback); the screen is not mounted, so the pin is what
    // fails if that refresh is lost, and the same invalidation is applied.
    expectAppRefresh(
        'lib/features/checkins/presentation/coach_checkin_review_screen.dart',
        'final ok = await service.submitCoachFeedback(',
        const ['coachSubmittedCheckinsProvider']);
    coach.container.invalidate(coachSubmittedCheckinsProvider);
    expect(await coach.read(coachSubmittedCheckinsProvider.future), isEmpty);

    // J10 · ClientC is told "Coach Feedback Ready", and the open hub shows
    // the feedback with no restart.
    await backend.signIn(clientC);
    expect((await client.read(checkinHistoryProvider.future)).single.feedback,
        isNull, reason: 'premise: held until the notification');
    final arrived = client.deliverNotifications();
    await settle();
    expect([for (final n in arrived) n['type']], ['checkin']);
    expect(arrived.single['title'], 'Coach Feedback Ready');
    expect(arrived.single['body'],
        'Avery Stone reviewed your check-in and left feedback.');
    final after = (await client.read(checkinHistoryProvider.future)).single;
    expect(after.status, CheckinStatus.reviewed);
    expect(after.feedback?.message, 'Sleep first this week.');
    expect(after.feedback?.recommendations, ['Lights out by 10:30']);
    expect(after.feedback?.coachName, 'Avery Stone');

    // Exactly the two notifications of the loop, one to each side.
    expect([for (final n in backend.rows('notifications')) (n['recipient_id'], n['type'])],
        [
          (coachA, 'coach_request'),
          (clientC, 'request_approved'),
          (coachA, 'weekly_checkins'),
          (clientC, 'checkin'),
        ]);
  });

  test('J10 authorization: CoachB cannot see or review ClientC\'s check-in',
      () async {
    final a = _device(coachA);
    final b = _device(coachB);
    final client = _device(clientC);
    await _activate(a, client);
    await backend.turn(client);
    expect((await _submit(clientC)).saved, isTrue);
    final row = backend.rows('weekly_checkins').single;

    await backend.turn(b);
    b.open(coachSubmittedCheckinsProvider);
    expect(await b.read(coachSubmittedCheckinsProvider.future), isEmpty,
        reason: "another coach's queue does not hold ClientC's week");
    final ok = await WeeklyCheckinService().submitCoachFeedback(
        checkinId: row['id'] as String,
        message: 'Not my client',
        recommendations: const [],
        coachName: 'Blake Reyes');
    expect(ok, isFalse,
        reason: 'a 0-row update is reported as a failure, not success');
    expect(backend.rows('weekly_checkins').single['status'], 'submitted');
    expect(backend.rows('notifications', {'recipient_id': clientC, 'type': 'checkin'}),
        isEmpty);
  });

  test('J9 failure case: the connection drops on submit → not saved, nobody told',
      () async {
    final coach = _device(coachA);
    final client = _device(clientC);
    await _activate(coach, client);
    await backend.turn(client);
    final notesBefore = backend.rows('notifications').length;

    backend.offline = true;
    final out = await _submit(clientC);
    backend.offline = false;
    expect(out, (saved: false, notified: false),
        reason: '"submitted" is never said for a check-in that did not save');
    expect(backend.rows('weekly_checkins'), isEmpty);
    expect(backend.rows('notifications'), hasLength(notesBefore));
    expect(await WeeklyCheckinService().weekStatus(), CheckinKnown.notDone);
    // NOT COVERED (J9): "offline → a failure message" and "the form keeps
    // its values" — the form (daily_checkin_screen.dart) is not mounted, so
    // neither the message it shows nor its fields are asserted; only the
    // service's answer the form acts on (`saved: false`) is.

    // Back online, the same answers save.
    expect(await _submit(clientC), (saved: true, notified: true));
    expect(backend.rows('weekly_checkins'), hasLength(1));
  });

  test('J9 resubmission (DEC 6 recorded, not judged): what happens today',
      () async {
    final coach = _device(coachA);
    final client = _device(clientC);
    await _activate(coach, client);

    // Before a review, a second submit overwrites the same week (one row),
    // names no coach again, and so tells the coach nothing new.
    await backend.turn(client);
    expect((await _submit(clientC)).notified, isTrue);
    final again = await _submit(clientC, notes: 'Edited');
    expect(again, (saved: true, notified: false));
    expect(backend.rows('weekly_checkins'), hasLength(1));
    expect(backend.rows('weekly_checkins').single['notes'], 'Edited');
    expect(backend.rows('notifications', {'type': 'weekly_checkins'}), hasLength(1));

    // After the review, PD8 (decided 2026-11-09): the week is done and is not
    // rewritten. Whether a resubmission should be possible later is pending
    // DEC 6 / OD-11; only today's recorded behaviour is asserted.
    await backend.turn(coach);
    expect(
        await WeeklyCheckinService().submitCoachFeedback(
            checkinId: backend.rows('weekly_checkins').single['id'] as String,
            message: 'Good',
            recommendations: const [],
            coachName: 'Avery Stone'),
        isTrue);
    await backend.turn(client);
    await expectLater(_submit(clientC, notes: 'After review'),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            WeeklyCheckinService.alreadyReviewedMessage)));
    expect(backend.rows('weekly_checkins').single['notes'], 'Edited');
    expect(backend.rows('weekly_checkins').single['status'], 'reviewed');
  });
}
