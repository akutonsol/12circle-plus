import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · M25-X-3 (REVIEW_S1 same-pattern list): `assignHabits`
// switches the client's active habits off (UPDATE), and only after that await
// inserts the new ones and sends the client a notice. Nothing checked the
// account in between: if A signed out, or B signed in, while the switch-off
// was out, the INSERT and the notice went out under the new session. RLS
// ("coach client habits", 185) refuses B's insert (it is stamped coach A), so
// the habits were not assigned either way; but a request was sent in another
// account's name (P0-FL-59d: for anyone but the account that started it,
// nothing is sent).
//
// The fix follows this file's own convention (`assignProgram`): the signed-in
// account is compared with the coach captured at the start, by id, after each
// await. After the switch-off nothing more is sent and, as `assignHabits`
// already refuses a call with nobody signed in ("habits were not assigned"),
// it throws a StateError the caller records (once). After the insert the
// habits ARE assigned: the notice is not sent, the stop is recorded, and the
// call returns, exactly as `assignProgram.notify`.
//
// NOT fixed (cannot be, without a product choice): the switch-off already ran
// as A, so A's client is left with no active habits, as before the fix.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). Arrivals are observed synchronously (no sleeps).
// HOW TO SEE IT FAIL: coach_program_service.dart from cplus-run/mission25/
// impl/S2/before/ (logs/X-3_before.log).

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

bool _switchOff(Sent s) => s.table == 'client_habits' && s.method == 'PATCH';
bool _insert(Sent s) => s.table == 'client_habits' && s.method == 'POST';
bool _notice(Sent s) => s.table == 'notifications';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late CoachProgramService svc;
  final habits = [
    {
      'name': 'Water',
      'emoji': 'w',
      'unit': 'oz',
      'category': 'h',
      'target_value': 64
    },
  ];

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

  /// Starts [start], runs [meanwhile] once a request matching [at] has
  /// arrived (it is held until then), releases it, and returns [start]'s
  /// future, already completed or failed.
  Future<Object?> during(Future<void> Function() start, bool Function(Sent) at,
      Future<void> Function() meanwhile) async {
    final hold = server.hold(at);
    final out = start();
    await server.arrived(at);
    await meanwhile();
    hold.complete();
    try {
      await out;
      return null;
    } catch (e) {
      return e;
    }
  }

  test(
      'control: as A -> switch-off, insert, notice, all as A, nothing recorded',
      () async {
    await svc.assignHabits(_client, habits);
    expect(server.log.map((s) => '${s.method} ${s.table} ${s.who}'), [
      'PATCH client_habits $memberA',
      'POST client_habits $memberA',
      'POST notifications $memberA',
    ]);
    expect(server.log[1].body, contains('"coach_id":"$memberA"'));
    expect(reported, isEmpty);
  });

  test('control: a token refresh during the switch-off is still A', () async {
    final e = await during(
        () => svc.assignHabits(_client, habits), _switchOff, refreshSession);
    expect(e, isNull);
    expect(server.log.map((s) => '${s.method} ${s.table} ${s.who}'), [
      'PATCH client_habits $memberA',
      'POST client_habits $memberA',
      'POST notifications $memberA',
    ]);
    expect(reported, isEmpty);
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), memberB),
    ('signed out', signOut, 'anon'),
  ]) {
    group(name, () {
      test(
          'during the switch-off: no insert and no notice for anyone but A; '
          'refused, for the caller to record', () async {
        final e = await during(
            () => svc.assignHabits(_client, habits), _switchOff, change);
        expect(server.log.where((s) => s.who != memberA), isEmpty,
            reason: 'X-3: the insert and the notice went out as $who');
        expect(server.log.map((s) => '${s.method} ${s.table}'),
            ['PATCH client_habits'],
            reason: 'nothing after the switch-off');
        expect(e, accountChanged,
            reason: 'the habits were NOT assigned: never a normal return, '
                'which the sheet reads as "Habits assigned!"');
        expect(reported, isEmpty,
            reason: 'not recorded here: the caller records what it catches '
                '(AssignHabitsSheet._save), once');
      });

      test(
          'during the insert: the habits are assigned (as A); the notice is '
          'not sent, and that is recorded once', () async {
        final e = await during(
            () => svc.assignHabits(_client, habits), _insert, change);
        expect(e, isNull, reason: 'assigned: as assignProgram, it returns');
        expect(server.log.where(_notice), isEmpty,
            reason: 'X-3: the notice went out as $who');
        expect(server.log.where((s) => s.who != memberA), isEmpty);
        expect(server.writes.map((s) => '${s.method} ${s.table}'),
            ['PATCH client_habits', 'POST client_habits']);
        expect(reported.map((f) => f.origin),
            ['CoachProgramService.assignHabits.notify']);
        expect(reported.single.error, accountChanged);
      });
    });
  }

  test('pinned: a failed insert as A still throws, and no notice is sent',
      () async {
    server.failing = _insert;
    await expectLater(
        svc.assignHabits(_client, habits), throwsA(isA<PostgrestException>()));
    expect(server.log.where(_notice), isEmpty);
    expect(reported, isEmpty);
  });
}
