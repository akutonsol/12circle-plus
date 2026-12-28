import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';
import '../support/two_member_postgrest.dart' show TwoMemberPostgrest;

// Mission 33 · PK-9 (sibling of D7 / PK-4; QA finding 1 of the PK-3/4/5
// review): the coach's Clients roster follows an assignment made from Coach
// Copilot's "Approve & assign".
//
// `coachClientsProvider` is not autoDispose and re-reads only on
// `coach_client_relationships` changes. `_approve` re-read the client page and
// the schedule after the assignment saved, but not the roster, so the Clients
// roster kept naming the program just replaced until the dashboard reloaded.
//
// Controls: a failed assignment re-reads nothing; an account switch before the
// assignment's answer re-reads nothing as the new account (nor as the old).
//
// Harness: the real roster provider and the real auth client on the two-coach
// fake (support/two_coach_postgrest.dart), as PK-4's test. MOCKED.
// HOW TO SEE IT FAIL: drop `c.invalidate(coachClientsProvider)` from
// `_approve`'s post-assignment `refreshForAccount`.

const _client = 'cl-9';
const _post = 'POST workout_program_assignments:$memberA';

Map<String, Object?> _assignment(String name, String at) => {
      'id': 'wpa-$name',
      'program_id': 'prog-$name',
      'client_id': _client,
      'coach_id': memberA,
      'status': 'active',
      'assigned_at': at,
      'start_date': '2026-12-01',
      'current_week': 1,
      'workout_programs': {'name': name},
    };

/// The two-coach fake, plus the engine's answer (an object, not rows).
class _Server extends TwoCoachPostgrest {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rpc/generate_workout')) {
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
    return super.send(request);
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

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server
      ..seed('coach_client_relationships', memberA, [
        {'client_id': _client, 'coach_id': memberA, 'status': 'active'}
      ])
      ..seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Jordan', 'last_name': 'Test'}
      ])
      ..seed('rpc/get_client_assessment', memberA, [
        {
          'client_id': _client,
          'has_assessment': true,
          'fitness_goal': 'lose_fat',
          'experience_level': 'Beginner',
          'training_location': 'home',
          'has_injuries': false,
          'injury_locations': '',
        }
      ])
      ..seed('workout_program_assignments', memberA,
          [_assignment('Old Plan', '2026-12-01T00:00:00Z')]);
    await signInAs(memberA);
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

  /// Copilot, with the roster alive beside it (the dashboard keeps it: the
  /// provider is not autoDispose), a recommendation generated for Jordan.
  Future<void> generate(WidgetTester tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(tester.view.reset);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      // The role gate: whoever is signed in is a coach.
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
    await tester.tap(find.text('Generate recommendation'));
    await pumpUntil(tester, () => seen(find.text('Approve & assign')),
        what: 'a recommendation to approve');
    await frames(tester, 2);
    // What the server holds once the assignment lands: the new program is the
    // client's newest active one.
    server.seed('workout_program_assignments', memberA, [
      _assignment('Copilot session', '2026-12-27T00:00:00Z'),
      _assignment('Old Plan', '2026-12-01T00:00:00Z'),
    ]);
    server.calls.clear();
  }

  Future<void> approve(WidgetTester tester) async {
    await tester.ensureVisible(find.text('Approve & assign'));
    await tester.tap(find.text('Approve & assign'));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  testWidgets(
      'PK-9: a saved Copilot assignment re-reads the roster, as the coach, '
      'and the roster names it', (tester) async {
    await generate(tester);
    expect(rosterProgram(), 'Old Plan', reason: 'premise');

    await approve(tester);
    await pumpUntil(tester, () => seen(find.text('Assigned to Jordan ✓')),
        what: 'the assignment saved');
    await frames(tester, 10);
    expect(server.count(_post), 1, reason: 'premise: assigned once, as A');
    expect(rosterReads(memberA), greaterThanOrEqualTo(1),
        reason: 'THE defect (PK-9): the roster was not re-read after the '
            'Copilot assignment saved');
    expect(rosterProgram(), 'Copilot session',
        reason: 'THE defect (PK-9): the roster still names the program just '
            'replaced');
    expect(rosterReads(memberB), 0, reason: 'nothing read as anyone else');
    expect(find.text('Assigned to Jordan ✓'), findsOneWidget,
        reason: 'the words are unchanged');
    await unmount(tester);
  });

  testWidgets('control: a failed Copilot assignment does not re-read the roster',
      (tester) async {
    await generate(tester);
    server.fails.add(_post);

    await approve(tester);
    await pumpUntil(tester, () => seen(find.text('Assign failed.')),
        what: 'the failure said');
    await frames(tester, 10);
    expect(server.count(_post), 1, reason: 'premise: the assignment was sent');
    expect(rosterReads(memberA), 0,
        reason: 'nothing was assigned: the roster is not re-read');
    expect(rosterProgram(), 'Old Plan',
        reason: 'the roster keeps what it read');
    await unmount(tester);
  });

  testWidgets(
      'control: an account switch before the answer re-reads nothing as the '
      'new account', (tester) async {
    await generate(tester);
    final held = Completer<void>();
    server.holds[_post] = held;

    await approve(tester);
    await pumpUntil(tester, () => server.count(_post) == 1,
        what: 'premise: the assignment is out');

    await tester.runAsync(() => signInAs(memberB));
    await pumpUntil(tester, () => c.read(currentUserProvider)?.id == memberB,
        what: 'signed in: B');
    // B's own roster settles on its own (it follows the signed-in account).
    await frames(tester, 10);
    final bReadsBefore = rosterReads(memberB);
    final aReadsBefore = rosterReads(memberA);
    final bCallsBefore = server.calls.where((k) => k.endsWith(memberB)).length;

    held.complete();
    await frames(tester, 10);

    expect(rosterReads(memberB), bReadsBefore,
        reason: "A's assignment answer must not refresh the roster as B");
    expect(rosterReads(memberA), aReadsBefore,
        reason: 'nor read anything more as A after A left');
    expect(server.calls.where((k) => k.endsWith(memberB)).length, bCallsBefore,
        reason: "A's assignment answer sends nothing at all as B");
    expect(server.writes.where((w) => w.who == memberB), isEmpty,
        reason: 'nothing written as B');
    await unmount(tester);
  });
}
