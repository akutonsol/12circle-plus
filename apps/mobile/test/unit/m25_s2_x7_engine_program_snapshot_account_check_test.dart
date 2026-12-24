import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · M25-X-7 (REVIEW_S1 same-pattern list):
// `createEngineProgram` saves the programme (`createProgram`, an INSERT
// stamped with the coach signed in at the start) and, after that await, asks
// for its v1 snapshot (`snapshot_program_version`). Nothing checked the
// account in between: after A -> B (or a sign-out) while the insert was out,
// the snapshot RPC went out under the new session (P0-FL-59d).
//
// The fix is this file's own `assignProgram` check, in shape: the programme
// is saved, so the snapshot is not asked for, the stop is recorded once under
// the snapshot's own origin (as M17 WK-2 records a failed snapshot), and the
// saved programme's id is returned as before.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). Arrivals are observed synchronously (no sleeps).
// HOW TO SEE IT FAIL: coach_program_service.dart from cplus-run/mission25/
// impl/S2/before/ (logs/X-7_before.log).

/// [CoachToolsServer] that also says when a request has ARRIVED.
class _Server extends CoachToolsServer {
  final _arrivals = <(bool Function(Sent), Completer<void>)>[];

  Future<void> arrived(bool Function(Sent) match) {
    final c = Completer<void>();
    _arrivals.add((match, c));
    _check();
    return c.future;
  }

  void _check() {
    for (final (match, c) in _arrivals) {
      if (!c.isCompleted && log.any(match)) c.complete();
    }
  }

  @override
  void reset() {
    super.reset();
    _arrivals.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final answer = super.send(request); // logs before its first await
    _check();
    return answer;
  }
}

bool _insert(Sent s) => s.table == 'workout_programs' && s.method == 'POST';
bool _snapshot(Sent s) => s.table == 'snapshot_program_version';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late CoachProgramService svc;
  const strategy = {'program_type': 'Strength', 'duration_weeks': 8};
  const plan = {'duration_weeks': 8};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = CoachProgramService()..lastError = 'stale';
  });
  tearDown(resetFailureSink);

  final accountChanged = isA<StateError>().having(
      (e) => e.message, 'message', contains('the signed-in account changed'));

  Future<String?> during(
      bool Function(Sent) at, Future<void> Function() meanwhile) async {
    final hold = server.hold(at);
    final out = svc.createEngineProgram(strategy, plan);
    await server.arrived(at);
    await meanwhile();
    hold.complete();
    return out;
  }

  test('control: as A -> the insert (stamped A), then the snapshot, as A',
      () async {
    expect(await svc.createEngineProgram(strategy, plan), 'row-1');
    expect(server.log.map((s) => '${s.table} ${s.who}'), [
      'workout_programs $memberA',
      'snapshot_program_version $memberA',
    ]);
    expect(server.log.first.json['coach_id'], memberA);
    expect(reported, isEmpty);
    expect(svc.lastError, isNull);
  });

  test('control: a token refresh during the insert is still A', () async {
    expect(await during(_insert, refreshSession), 'row-1');
    expect(server.log.map((s) => '${s.table} ${s.who}'), [
      'workout_programs $memberA',
      'snapshot_program_version $memberA',
    ]);
    expect(reported, isEmpty);
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), memberB),
    ('signed out', signOut, 'anon'),
  ]) {
    test(
        '$name during the insert: the programme is saved as A and returned; '
        'no snapshot for anyone else; recorded once', () async {
      expect(await during(_insert, change), 'row-1',
          reason: 'the programme IS saved (M17 WK-2: it is returned)');
      expect(server.log.where(_snapshot), isEmpty,
          reason: 'X-7: the snapshot RPC went out as $who');
      expect(server.log.where((s) => s.who != memberA), isEmpty);
      expect(reported.map((f) => f.origin),
          ['CoachProgramService.snapshotProgramVersion']);
      expect(reported.single.error, accountChanged);
      expect(svc.lastError, isNull, reason: 'the save did not fail');
    });
  }

  test('pinned: a failed snapshot as A is recorded; the id is returned',
      () async {
    server.failing = _snapshot;
    expect(await svc.createEngineProgram(strategy, plan), 'row-1');
    expect(reported.map((f) => f.origin),
        ['CoachProgramService.snapshotProgramVersion']);
  });
}
