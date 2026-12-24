import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · M25-X-5 (REVIEW_S1 same-pattern list): `endCurrentPeriod`
// reads the member's open period (SELECT, await) and then UPDATEs it by id.
// Nothing checked the account in between: after A -> B (or a sign-out) while
// the read was out, the UPDATE of A's row went out under the new session
// (P0-FL-59d). It has no `.select`, so the 0 rows RLS leaves it answered as
// done: the call said true ("period ended") on A's sheet.
//
// The fix: the member captured at the start (`_requireUid`) must still be the
// one signed in before the UPDATE; otherwise nothing is sent and, as this
// file refuses a write with nobody signed in, a StateError is thrown for the
// caller to record (once; the sheet's existing failure words, never this
// text).
//
// NOT fixed here (recorded): a 0-row UPDATE by A herself still answers true.
// No write in cycle_service.dart asks for its rows (`.select`), so there is no
// sibling convention in the file to follow.
// (M26 · W1 · X-5b: since fixed. The UPDATE asks for its row back
// (`.select('id')`) and no row throws a StateError for the sheet's existing
// failure words; see m26_w1_x5b_end_period_zero_rows_test.dart. Comment
// only; nothing in this file changed.)
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). Arrivals are observed synchronously (no sleeps).
// HOW TO SEE IT FAIL: cycle_service.dart from cplus-run/mission25/impl/S2/
// before/ (logs/X-5_before.log).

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

bool _read(Sent s) => s.table == 'cycle_logs' && s.method == 'GET';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late CycleService svc;
  final end = DateTime(2026, 12, 9);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.tables['cycle_logs'] = [
      {'id': 'log-a', 'user_id': memberA, 'start_date': '2026-12-04'},
    ];
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = CycleService();
  });
  tearDown(resetFailureSink);

  final accountChanged = isA<StateError>().having(
      (e) => e.message, 'message', contains('the signed-in account changed'));

  Future<Object?> during(Future<void> Function() meanwhile) async {
    final hold = server.hold(_read);
    final out = svc.endCurrentPeriod(end);
    await server.arrived(_read);
    await meanwhile();
    hold.complete();
    try {
      return await out;
    } catch (e) {
      return e;
    }
  }

  test('control: as A -> her open period is read and ended, as A', () async {
    expect(await svc.endCurrentPeriod(end), isTrue);
    expect(server.log.map((s) => '${s.method} ${s.table} ${s.who}'), [
      'GET cycle_logs $memberA',
      'PATCH cycle_logs $memberA',
    ]);
    expect(server.log.last.query, contains('id=eq.log-a'));
    expect(server.log.last.json, {'end_date': '2026-12-09'});
    expect(reported, isEmpty);
  });

  test('control: a token refresh during the read is still A', () async {
    expect(await during(refreshSession), isTrue);
    expect(
        server.writes.map((s) => '${s.method} ${s.who}'), ['PATCH $memberA']);
  });

  test('pinned: no open period -> false, nothing written', () async {
    server.tables['cycle_logs']!.clear();
    expect(await svc.endCurrentPeriod(end), isFalse);
    expect(server.writes, isEmpty);
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), memberB),
    ('signed out', signOut, 'anon'),
  ]) {
    test(
        '$name during the read: no UPDATE for anyone but A, and never '
        '"ended"', () async {
      final out = await during(change);
      expect(server.writes, isEmpty,
          reason: "X-5: A's period was updated as $who");
      expect(server.log.where((s) => s.who != memberA), isEmpty);
      expect(out, accountChanged,
          reason: 'X-5: it answered true ("period ended") for a write that '
              'matched nothing');
      expect(reported, isEmpty,
          reason: 'the caller records what it catches, once');
    });
  }
}
