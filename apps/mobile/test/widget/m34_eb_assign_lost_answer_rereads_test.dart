import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show clientDetailProvider;
import 'package:circle_fitness/features/coach/domain/package_provider.dart'
    show clientScheduleProvider;
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';
import '../support/two_member_postgrest.dart' show TwoMemberPostgrest;

// Mission 34 · EB (security m34 findings 3 and 6, QA m34_qa_a finding 5,
// m34_qa_b finding 1; M32 · LA-1 class): an assignment whose answer was LOST
// after it committed (isNetworkFailure) re-reads what a saved one re-reads.
//
// The client page's Assign sheet (PK-4 path) and Coach Copilot's "Approve &
// assign" (PK-9 path) re-read the page and the Clients roster only on a
// confirmed save. A lost answer may hide a committed assignment, so both kept
// naming the replaced program. The coach dashboard's accept already re-reads
// on a lost answer (`if (lost)`); this mirrors it, under the same account
// check (refreshForAccount). The failure words are unchanged (C.5 #4 is the
// owner's: what to SAY after a lost-but-committed write).
//
// Controls: an answered refusal (500) re-reads nothing; an account switch
// while the lost answer is out re-reads nothing for B and sends nothing more
// as A.
//
// Harness: the real auth client and the two-coach fake
// (support/two_coach_postgrest.dart), with a "lost after commit" key set kept
// in this file (as m33_pk3's). MOCKED.
// HOW TO SEE IT FAIL: drop `if (isNetworkFailure(e)) reread();` from
// `_AssignProgramSheet._assign`, or `if (assignSent && isNetworkFailure(e))
// rereadAssigned();` from `CoachCopilotScreen._approve`.

const _post = 'POST workout_program_assignments:$memberA';
const _lostError = SocketException('Connection reset by peer');

/// The two-coach fake, plus the engine's answer, plus [lost]: a request keyed
/// there reaches the server (recorded, held, committed) and its answer is then
/// lost on the way back.
class _Server extends TwoCoachPostgrest {
  final lost = <String>{};

  @override
  void reset() {
    super.reset();
    lost.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/rpc/generate_workout')) {
      calls.add('POST rpc/generate_workout:${TwoMemberPostgrest.who(request)}');
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'selected': [
              {'name': 'Goblet squat', 'score': 80, 'pattern': 'squat'},
            ],
            'trace': [],
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    final answer = await super.send(request);
    if (!path.startsWith('/auth/v1/')) {
      final key = '${request.method} ${path.split('/').last}:'
          '${TwoMemberPostgrest.who(request)}';
      if (lost.contains(key)) throw _lostError;
    }
    return answer;
  }
}

void main() {
  late _Server server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initTwoMemberSupabase(server);
  });

  tearDown(resetFailureSink);

  Future<void> frames(WidgetTester tester, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  bool seen(Finder f) => f.evaluate().isNotEmpty;

  String? rosterProgram() {
    final rows = c.read(coachClientsProvider).valueOrNull;
    if (rows == null || rows.isEmpty) return null;
    return rows.first['program_name'] as String?;
  }

  int rosterReads(String who) =>
      server.count('GET coach_client_relationships:$who');

  int callsAs(String who) => server.calls.where((k) => k.endsWith(':$who')).length;

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  // ── The client page's Assign sheet (PK-4 path) ───────────────────────────
  group('client page: Assign sheet', () {
    const client = 'cl-1';

    Map<String, Object?> assignment(String name, String at) => {
          'id': 'wpa-$name',
          'program_id': 'prog-$name',
          'client_id': client,
          'coach_id': memberA,
          'status': 'active',
          'assigned_at': at,
          'start_date': '2026-12-01',
          'current_week': 1,
          'workout_programs': {'name': name, 'goal': '', 'duration_weeks': 8},
        };

    setUp(() async {
      server.reset();
      reported.clear();
      setFailureSink(reported.add);
      server
        ..seed('coach_client_relationships', memberA, [
          {'client_id': client, 'coach_id': memberA, 'status': 'active'}
        ])
        ..seed('user_profiles', memberA, [
          {'id': client, 'first_name': 'Alma', 'last_name': 'Stone'}
        ])
        ..seed('rpc/get_client_assessment', memberA, [
          {'client_id': client, 'has_assessment': false}
        ])
        ..seed('subscriptions', memberA, [
          {'id': 's-1'}
        ])
        ..seed('workout_programs', memberA, [
          {'id': 'prog-a', 'name': 'Plan of A', 'duration_weeks': 8, 'goal': ''}
        ])
        ..seed('workout_program_assignments', memberA,
            [assignment('Old Plan', '2026-12-01T00:00:00Z')]);
      await signInAs(memberA);
    });

    String? pageProgram() {
      final page = c.read(clientDetailProvider(client)).valueOrNull;
      final a = page?['program_assignment'] as Map?;
      return (a?['workout_programs'] as Map?)?['name'] as String?;
    }

    Future<void> openSheet(WidgetTester tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 4600);
      addTearDown(tester.view.reset);
      c = ProviderContainer(overrides: [
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ]);
      c.listen(currentUserProvider, (_, __) {});
      c.listen(coachClientsProvider, (_, __) {});
      await tester.pumpWidget(UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(
              home: ClientDetailScreen(
                  clientId: client, clientName: 'Alma Stone', owner: memberA))));
      await pumpUntil(
          tester,
          () =>
              seen(find.text('Assign / Change Program')) &&
              rosterProgram() == 'Old Plan' &&
              pageProgram() == 'Old Plan',
          what: "A's client page and roster");
      await frames(tester);
      await tester.tap(find.text('Assign / Change Program').last);
      await pumpUntil(tester, () => seen(find.text('Plan of A')),
          what: 'the sheet, as A');
      await frames(tester);
      await tester.tap(find.text('Plan of A'));
      await frames(tester, 2);
      // What the server answers once the assignment commits: the new program
      // is the newest active one. (Only that row: this fake ignores the
      // page's `.limit(1)`, and `maybeSingle` refuses two rows, which the real
      // server never hands it.)
      server.seed('workout_program_assignments', memberA,
          [assignment('Plan of A', '2026-12-27T00:00:00Z')]);
      server.calls.clear();
    }

    testWidgets(
        'EB: a lost answer re-reads the page and the roster, as A; the failure '
        'words are unchanged', (tester) async {
      await openSheet(tester);
      server.lost.add(_post);

      await tester.tap(find.text('Assign Program'));
      await pumpUntil(
          tester,
          () => seen(find.text(
              "Couldn't assign the program — check your connection and try again.")),
          what: 'the (unchanged) failure said');
      await frames(tester, 10);
      expect(server.count(_post), 1, reason: 'premise: the write went out once');
      expect(rosterReads(memberA), greaterThanOrEqualTo(1),
          reason: 'THE defect (EB): a lost answer did not re-read the roster');
      // The page's read is a chain of requests: waited for, not counted.
      await pumpUntil(tester, () => pageProgram() == 'Plan of A',
          timeout: const Duration(seconds: 10),
          what: 'THE defect (EB): the client page to name the committed '
              'program (it kept the program replaced)');
      expect(rosterProgram(), 'Plan of A',
          reason: 'THE defect (EB): the roster names the program replaced');
      expect(callsAs(memberB), 0, reason: 'nothing read as anyone else');
      expect(find.text('Program assigned!'), findsNothing,
          reason: 'no success is claimed (C.5 #4 is the owner\'s)');
      await unmount(tester);
    });

    testWidgets('control: an answered refusal re-reads nothing',
        (tester) async {
      await openSheet(tester);
      server.fails.add(_post);

      await tester.tap(find.text('Assign Program'));
      await pumpUntil(
          tester, () => seen(find.textContaining("Couldn't assign the program")),
          what: 'the failure said');
      await frames(tester, 10);
      expect(rosterReads(memberA), 0, reason: 'refused: no roster re-read');
      expect(server.count('GET workout_program_assignments:$memberA'), 0,
          reason: 'refused: neither page nor roster re-read');
      expect(rosterProgram(), 'Old Plan');
      expect(pageProgram(), 'Old Plan');
      await unmount(tester);
    });

    testWidgets(
        'control: A -> B while the lost answer is out: nothing re-read for B, '
        'nothing sent as A after the switch', (tester) async {
      await openSheet(tester);
      server.lost.add(_post);
      final held = Completer<void>();
      server.holds[_post] = held;

      await tester.tap(find.text('Assign Program'));
      await frames(tester, 2);
      expect(server.count(_post), 1, reason: 'premise: the write is out');

      await tester.runAsync(() => signInAs(memberB));
      await pumpUntil(tester, () => c.read(currentUserProvider)?.id == memberB,
          what: 'signed in: B');
      await frames(tester, 10); // B's own roster settles on its own
      final bRoster = rosterReads(memberB);
      final bCalls = callsAs(memberB);
      final aCalls = callsAs(memberA);

      held.complete();
      await frames(tester, 10);

      expect(rosterReads(memberB), bRoster,
          reason: "A's lost answer must not refresh the roster as B");
      expect(callsAs(memberB), bCalls, reason: 'nothing at all sent as B');
      expect(callsAs(memberA), aCalls,
          reason: 'nothing sent as A after A left');
      expect(server.writes.where((w) => w.who == memberB), isEmpty);
      await unmount(tester);
    });
  });

  // ── Coach Copilot's "Approve & assign" (PK-9 path) ───────────────────────
  group('Coach Copilot: Approve & assign', () {
    const client = 'cl-9';

    Map<String, Object?> assignment(String name, String at) => {
          'id': 'wpa-$name',
          'program_id': 'prog-$name',
          'client_id': client,
          'coach_id': memberA,
          'status': 'active',
          'assigned_at': at,
          'start_date': '2026-12-01',
          'current_week': 1,
          'workout_programs': {'name': name},
        };

    setUp(() async {
      server.reset();
      reported.clear();
      setFailureSink(reported.add);
      server
        ..seed('coach_client_relationships', memberA, [
          {'client_id': client, 'coach_id': memberA, 'status': 'active'}
        ])
        ..seed('user_profiles', memberA, [
          {'id': client, 'first_name': 'Jordan', 'last_name': 'Test'}
        ])
        ..seed('rpc/get_client_assessment', memberA, [
          {
            'client_id': client,
            'has_assessment': true,
            'fitness_goal': 'lose_fat',
            'experience_level': 'Beginner',
            'training_location': 'home',
            'has_injuries': false,
            'injury_locations': '',
          }
        ])
        ..seed('workout_program_assignments', memberA,
            [assignment('Old Plan', '2026-12-01T00:00:00Z')]);
      await signInAs(memberA);
    });

    int scheduleReads(String who) => server.count('GET client_schedules:$who');

    /// Copilot, with the roster alive beside it, a recommendation generated
    /// for Jordan, and the client's schedule (a page read the assignment
    /// refreshes) watched while Jordan is selected (registered for A).
    Future<void> generate(WidgetTester tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(900, 3000);
      addTearDown(tester.view.reset);
      c = ProviderContainer(overrides: [
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        currentUserProfileProvider.overrideWith((ref) async {
          final u = ref.watch(currentUserProvider);
          return u == null ? null : {'id': u.id, 'role': 'coach'};
        }),
      ]);
      c.listen(currentUserProvider, (_, __) {});
      c.listen(coachClientsProvider, (_, __) {});
      await tester.pumpWidget(UncontrolledProviderScope(
          container: c, child: const MaterialApp(home: CoachCopilotScreen())));
      await pumpUntil(
          tester,
          () => seen(find.text('Jordan Test')) && rosterProgram() == 'Old Plan',
          what: "A's Copilot and roster");
      await frames(tester);
      await tester.tap(find.text('Jordan Test'));
      await frames(tester);
      await pumpUntil(tester, () => seen(find.text('Generate recommendation')),
          what: 'the client selected');
      c.listen(clientScheduleProvider(client), (_, __) {});
      await pumpUntil(tester, () => scheduleReads(memberA) == 1,
          what: "premise: the schedule read once, as A");
      await tester.tap(find.text('Generate recommendation'));
      await pumpUntil(tester, () => seen(find.text('Approve & assign')),
          what: 'a recommendation to approve');
      await frames(tester, 2);
      server.seed('workout_program_assignments', memberA, [
        assignment('Copilot session', '2026-12-27T00:00:00Z'),
        assignment('Old Plan', '2026-12-01T00:00:00Z'),
      ]);
      server.calls.clear();
    }

    Future<void> approve(WidgetTester tester) async {
      await tester.ensureVisible(find.text('Approve & assign'));
      await tester.tap(find.text('Approve & assign'));
    }

    testWidgets(
        'EB: a lost answer re-reads the roster and the page reads, as A; the '
        'failure words are unchanged', (tester) async {
      await generate(tester);
      server.lost.add(_post);

      await approve(tester);
      await pumpUntil(tester, () => seen(find.text('Assign failed.')),
          what: 'the (unchanged) failure said');
      await frames(tester, 10);
      expect(server.count(_post), 1, reason: 'premise: assigned once, as A');
      expect(rosterReads(memberA), greaterThanOrEqualTo(1),
          reason: 'THE defect (EB): a lost answer did not re-read the roster');
      expect(rosterProgram(), 'Copilot session',
          reason: 'THE defect (EB): the roster names the program replaced');
      expect(scheduleReads(memberA), greaterThanOrEqualTo(1),
          reason: "THE defect (EB): the client's page reads were not re-read");
      expect(callsAs(memberB), 0, reason: 'nothing read as anyone else');
      expect(find.textContaining('Assigned to'), findsNothing,
          reason: 'no success is claimed (C.5 #4 is the owner\'s)');
      await unmount(tester);
    });

    testWidgets(
        'control: a lost answer BEFORE the assignment (the session add) '
        're-reads no roster', (tester) async {
      await generate(tester);
      server.lost.add('POST program_workouts:$memberA');

      await approve(tester);
      await pumpUntil(tester, () => seen(find.text('Assign failed.')),
          what: 'the failure said');
      await frames(tester, 10);
      expect(server.count(_post), 0, reason: 'premise: never assigned');
      expect(rosterReads(memberA), 0, reason: 'nothing assigned: no re-read');
      expect(scheduleReads(memberA), 0);
      await unmount(tester);
    });

    testWidgets('control: an answered refusal re-reads nothing',
        (tester) async {
      await generate(tester);
      server.fails.add(_post);

      await approve(tester);
      await pumpUntil(tester, () => seen(find.text('Assign failed.')),
          what: 'the failure said');
      await frames(tester, 10);
      expect(server.count(_post), 1, reason: 'premise: the assignment was sent');
      expect(rosterReads(memberA), 0, reason: 'refused: no roster re-read');
      expect(scheduleReads(memberA), 0, reason: 'refused: no page re-read');
      expect(rosterProgram(), 'Old Plan');
      await unmount(tester);
    });

    testWidgets(
        'control: A -> B while the lost answer is out: nothing re-read for B, '
        'nothing sent as A after the switch', (tester) async {
      await generate(tester);
      server.lost.add(_post);
      final held = Completer<void>();
      server.holds[_post] = held;

      await approve(tester);
      await pumpUntil(tester, () => server.count(_post) == 1,
          what: 'premise: the assignment is out');

      await tester.runAsync(() => signInAs(memberB));
      await pumpUntil(tester, () => c.read(currentUserProvider)?.id == memberB,
          what: 'signed in: B');
      await frames(tester, 10);
      final bRoster = rosterReads(memberB);
      final bCalls = callsAs(memberB);
      final aCalls = callsAs(memberA);

      held.complete();
      await frames(tester, 10);

      expect(rosterReads(memberB), bRoster,
          reason: "A's lost answer must not refresh the roster as B");
      expect(callsAs(memberB), bCalls, reason: 'nothing at all sent as B');
      expect(callsAs(memberA), aCalls,
          reason: 'nothing sent as A after A left');
      expect(server.writes.where((w) => w.who == memberB), isEmpty);
      expect(find.text('Assign failed.'), findsNothing,
          reason: "A's failure is not said on B's screen");
      await unmount(tester);
    });
  });
}
