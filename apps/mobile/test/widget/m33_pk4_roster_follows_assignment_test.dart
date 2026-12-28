import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 33 · PK-4 · D7 (CN-1 note F2): the coach's Clients roster follows an
// assignment made from the client page.
//
// `coachClientsProvider` is not autoDispose and re-reads only on
// `coach_client_relationships` changes. `_AssignProgramSheet._assign` re-read
// the client page and the schedule but not the roster, so the roster (and the
// program figures built from it) kept naming the program just replaced until
// the dashboard reloaded.
//
// Controls: a failed assignment re-reads nothing; an account switch before the
// assignment's answer re-reads nothing as the new account.
//
// HOW TO SEE IT FAIL: drop `c.invalidate(coachClientsProvider)` from `_assign`.

const _client = 'cl-1';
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
      'workout_programs': {'name': name, 'goal': '', 'duration_weeks': 8},
    };

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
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
        {'id': _client, 'first_name': 'Alma', 'last_name': 'Stone'}
      ])
      ..seed('rpc/get_client_assessment', memberA, [
        {'client_id': _client, 'has_assessment': false}
      ])
      ..seed('subscriptions', memberA, [
        {'id': 's-1'}
      ])
      ..seed('workout_programs', memberA, [
        {'id': 'prog-a', 'name': 'Plan of A', 'duration_weeks': 8, 'goal': ''}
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

  /// The client page, with the roster alive beside it (the dashboard keeps it:
  /// the provider is not autoDispose), and the Assign sheet open on Plan of A.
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
                clientId: _client, clientName: 'Alma Stone', owner: memberA))));
    await pumpUntil(
        tester,
        () =>
            seen(find.text('Assign / Change Program')) &&
            rosterProgram() == 'Old Plan',
        what: "A's client page and roster");
    await frames(tester);
    await tester.tap(find.text('Assign / Change Program').last);
    await pumpUntil(tester, () => seen(find.text('Plan of A')),
        what: 'the sheet, as A');
    await frames(tester);
    await tester.tap(find.text('Plan of A'));
    await frames(tester, 2);
    // What the server holds once the assignment lands: the new program is the
    // client's newest active one.
    server.seed('workout_program_assignments', memberA, [
      _assignment('Plan of A', '2026-12-27T00:00:00Z'),
      _assignment('Old Plan', '2026-12-01T00:00:00Z'),
    ]);
    server.calls.clear();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  int rosterReads(String who) =>
      server.count('GET coach_client_relationships:$who');

  testWidgets('D7: a saved assignment re-reads the roster, which names it',
      (tester) async {
    await openSheet(tester);
    expect(rosterProgram(), 'Old Plan', reason: 'premise');

    await tester.tap(find.text('Assign Program'));
    await pumpUntil(tester, () => seen(find.text('Program assigned!')),
        what: 'the assignment saved');
    await frames(tester, 10);
    expect(rosterReads(memberA), greaterThanOrEqualTo(1),
        reason: 'THE defect (D7): the roster was not re-read after the '
            'assignment saved');
    expect(rosterProgram(), 'Plan of A',
        reason: 'THE defect (D7): the roster still names the program just '
            'replaced');
    expect(rosterReads(memberA), greaterThanOrEqualTo(1),
        reason: 'the roster re-read its source as the coach who assigned');
    expect(server.count('GET workout_program_assignments:$memberA'),
        greaterThanOrEqualTo(2),
        reason: 'the page AND the roster re-read the assignments');
    await unmount(tester);
  });

  testWidgets('control: a failed assignment does not re-read the roster',
      (tester) async {
    await openSheet(tester);
    server.fails.add(_post);

    await tester.tap(find.text('Assign Program'));
    await pumpUntil(
        tester, () => seen(find.textContaining("Couldn't assign the program")),
        what: 'the failure said');
    await frames(tester, 10);
    expect(rosterReads(memberA), 0,
        reason: 'nothing was saved: the roster is not re-read');
    expect(rosterProgram(), 'Old Plan',
        reason: 'the roster keeps what it read');
    await unmount(tester);
  });

  testWidgets(
      'control: an account switch before the answer re-reads nothing as the '
      'new account', (tester) async {
    await openSheet(tester);
    final held = Completer<void>();
    server.holds[_post] = held;

    await tester.tap(find.text('Assign Program'));
    await frames(tester, 2);
    expect(server.count(_post), 1, reason: 'premise: the write is out');

    await tester.runAsync(() => signInAs(memberB));
    await pumpUntil(tester, () => c.read(currentUserProvider)?.id == memberB,
        what: 'signed in: B');
    // B's own roster settles on its own (it follows the signed-in account).
    await frames(tester, 10);
    final bReadsBefore = rosterReads(memberB);
    final aReadsBefore = rosterReads(memberA);

    held.complete();
    await frames(tester, 10);

    expect(rosterReads(memberB), bReadsBefore,
        reason: "A's assignment answer must not refresh the roster as B");
    expect(rosterReads(memberA), aReadsBefore,
        reason: 'nor read anything more as A after A left');
    expect(server.calls.where((k) => k.endsWith(memberB) && k.startsWith('POST')),
        isEmpty,
        reason: 'nothing written as B');
    await unmount(tester);
  });
}
