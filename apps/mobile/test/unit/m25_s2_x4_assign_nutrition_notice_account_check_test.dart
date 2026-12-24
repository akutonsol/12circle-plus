import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · M25-X-4 (REVIEW_S1 same-pattern list):
// `assignNutritionPlan` saves the plan in one RPC (`assign_nutrition_plan`,
// coach_id from auth.uid()) and, after that await, sends the client the
// notice "Your coach has set your nutrition targets". Nothing checked the
// account in between: after A -> B (or a sign-out) while the RPC was out, the
// notice went out under the new session (P0-FL-59d). `may_notify` usually
// refuses it; it was best-effort and recorded as a failure.
//
// The fix is this file's own `assignProgram.notify` check, word for word in
// shape: the plan is saved, so the notice is not sent, the stop is recorded
// once (StateError "client not notified: the signed-in account changed") and
// the call returns.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). Arrivals are observed synchronously (no sleeps).
// HOW TO SEE IT FAIL: coach_program_service.dart from cplus-run/mission25/
// impl/S2/before/ (logs/X-4_before.log).

const _client = 'client-1';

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

bool _rpc(Sent s) => s.table == 'assign_nutrition_plan';
bool _notice(Sent s) => s.table == 'notifications';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late CoachProgramService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = CoachProgramService();
  });
  tearDown(resetFailureSink);

  final accountChanged = isA<StateError>().having(
      (e) => e.message, 'message', contains('the signed-in account changed'));

  Future<void> assign() => svc.assignNutritionPlan(_client,
      calories: 2000, protein: 150, carbs: 200, fat: 60);

  Future<void> during(
      bool Function(Sent) at, Future<void> Function() meanwhile) async {
    final hold = server.hold(at);
    final out = assign();
    await server.arrived(at);
    await meanwhile();
    hold.complete();
    await out;
  }

  test('control: as A -> the RPC, then the notice, both as A', () async {
    await assign();
    expect(server.log.map((s) => '${s.table} ${s.who}'), [
      'assign_nutrition_plan $memberA',
      'notifications $memberA',
    ]);
    expect(server.log.last.json['type'], 'nutrition_assigned');
    expect(reported, isEmpty);
  });

  test('control: a token refresh during the RPC is still A', () async {
    await during(_rpc, refreshSession);
    expect(server.log.map((s) => '${s.table} ${s.who}'), [
      'assign_nutrition_plan $memberA',
      'notifications $memberA',
    ]);
    expect(reported, isEmpty);
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), memberB),
    ('signed out', signOut, 'anon'),
  ]) {
    test(
        '$name during the RPC: the plan is saved as A, the notice is not '
        'sent, and that is recorded once', () async {
      await during(_rpc, change); // returns: the plan is saved
      expect(server.log.where(_notice), isEmpty,
          reason: 'X-4: the notice went out as $who');
      expect(server.log.where((s) => s.who != memberA), isEmpty);
      expect(server.log.map((s) => s.table), ['assign_nutrition_plan']);
      expect(reported.map((f) => f.origin),
          ['CoachProgramService.assignNutritionPlan.notify']);
      expect(reported.single.error, accountChanged);
    });
  }

  test('pinned: a failed notice as A is recorded, the call returns', () async {
    server.failing = _notice;
    await assign();
    expect(reported.map((f) => f.origin),
        ['CoachProgramService.assignNutritionPlan.notify']);
  });
}
