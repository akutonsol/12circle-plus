import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S3 · M25-X-6 (REVIEW_S1 R2, REVIEW_S2 F7): `clearCoachVoice`
// removes the recording (storage `remove`, an await) and, when that answers
// EMPTY (an object it may not delete, or one already gone), asks whether it is
// still there (`_coachMediaExists`, a storage `list`). Nothing checked the
// account in between: after A -> B (or a sign-out) while the remove was out,
// the list of A's folder went out under the new session. It is a read, and
// the check before the row update (`_accountChanged`, the one after
// `if (row == null)`) then answered false with one record.
//
// The fix is that same check, before the list: the outcome is the one that
// check gives today (false, one record "the signed-in account changed",
// `lastError` identical to `recordedError`), and no list is sent for anyone.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). The empty remove answer is local to this file (as
// m25_s2_r5_drop_coach_voice_second_check_test.dart): it is what Storage
// answers when it removed nothing. Arrivals are observed synchronously.
// HOW TO SEE IT FAIL: custom_exercise_service.dart from cplus-run/mission25/
// impl/S3/before/ (logs/X-6_before.log).

const _path = 'voice/$memberA/ex-1-1700000000000.m4a';

/// [CoachToolsServer] that also says when a request has ARRIVED, and whose
/// storage `remove` can answer that it removed nothing.
class _Server extends CoachToolsServer {
  final _arrivals = <(bool Function(Sent), Completer<void>)>[];
  bool removesNothing = false;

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
    removesNothing = false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final answer = super.send(request); // logs (and holds) as before
    _check();
    if (removesNothing &&
        request.method == 'DELETE' &&
        request.url.path.startsWith('/storage/v1/')) {
      return answer.then((_) => http.StreamedResponse(
          Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'}));
    }
    return answer;
  }
}

bool _remove(Sent s) =>
    s.path.startsWith('/storage/v1/') && s.method == 'DELETE';
bool _list(Sent s) => s.path.startsWith('/storage/v1/object/list/');
bool _update(Sent s) =>
    s.table == 'coach_exercise_media' && s.method == 'PATCH';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late CustomExerciseService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.tables['coach_exercise_media'] = [
      {'coach_id': memberA, 'exercise_id': 'ex-1', 'voice_url': _path},
    ];
    server.zeroRows = (s) => s.who != memberA;
    server.removesNothing = true;
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = CustomExerciseService()..lastError = 'stale';
  });
  tearDown(resetFailureSink);

  final accountChanged = isA<StateError>().having((e) => e.message, 'message',
      contains('clearCoachVoice: the signed-in account changed'));

  test(
      'control: the remove answers empty with A signed in -> A asks whether '
      'it is still there (it is not), then clears the row: true', () async {
    expect(await svc.clearCoachVoice('ex-1', expectedUid: memberA), isTrue);
    expect(server.log.where(_list).map((s) => s.who), [memberA]);
    expect(server.log.where(_update).map((s) => s.who), [memberA]);
    expect(reported, isEmpty);
    expect(svc.lastError, isNull);
  });

  test('control: a token refresh while the remove is out is still A', () async {
    final hold = server.hold(_remove);
    final out = svc.clearCoachVoice('ex-1', expectedUid: memberA);
    await server.arrived(_remove);
    await refreshSession();
    hold.complete();
    expect(await out, isTrue);
    expect(server.log.where(_list).map((s) => s.who), [memberA]);
    expect(server.log.where((s) => s.who != memberA), isEmpty);
    expect(reported, isEmpty);
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), 'B'),
    ('signed out', signOut, 'anon'),
  ]) {
    test(
        '$name while the remove is out, and it answers empty: no list for '
        'anyone; false, recorded once (as the check before the update)',
        () async {
      final hold = server.hold(_remove);
      final out = svc.clearCoachVoice('ex-1', expectedUid: memberA);
      await server.arrived(_remove);
      await change();
      hold.complete();
      expect(await out, isFalse);
      expect(server.log.where(_remove).map((s) => s.who), [memberA]);
      expect(server.log.where(_list), isEmpty,
          reason: 'X-6: the list of A\'s folder went out as $who');
      expect(server.log.where((s) => s.who != memberA), isEmpty);
      expect(server.log.where(_update), isEmpty);
      expect(reported.map((f) => f.origin),
          ['CustomExerciseService.clearCoachVoice']);
      expect(reported.single.error, accountChanged);
      expect(svc.lastError, accountChanged);
      expect(identical(svc.lastError, svc.recordedError), isTrue);
    });
  }
}
