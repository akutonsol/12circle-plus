import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · S1-R5 (REVIEW_S1): `_dropCoachVoice` asks twice whether
// its coach is still signed in (`requireUploader()`): before the storage
// `remove`, and again before the `list` that runs when `remove` answered
// empty (an object it may not delete, or one already gone). Only the first
// was exercised: the shared fake's `remove` always echoes what it was asked
// to remove, so the `list` branch never ran, and a mutant deleting the second
// check survived.
//
// Pinned here, not changed: the remove answers EMPTY, and the account changes
// while it is out. The list is then not sent for anyone, and the leftover is
// recorded under the caller's cleanup origin with its path.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). The empty remove answer is local to this file: it is what Storage
// answers when it removed nothing. Arrivals are observed synchronously.
// This guard pre-exists (M24 I4_X2), so this test cannot fail first; the
// mutant that deletes it (logs/mut_S1-R5_*.log) is the evidence.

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
    svc = CustomExerciseService();
  });
  tearDown(resetFailureSink);

  test(
      'control: the remove answers empty with A signed in -> A asks whether '
      'it is still there (it is not): no record', () async {
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.log.where(_list).map((s) => s.who), [memberA]);
    expect(reported, isEmpty);
  });

  for (final (name, change) in [
    ('A -> B', () => signInAs(memberB)),
    ('signed out', signOut),
  ]) {
    test(
        '$name while the remove is out, and it answers empty: no list for '
        'anyone; the leftover is recorded once with its path', () async {
      final hold = server.hold(_remove);
      final out = svc.deleteExercise('ex-1');
      await server.arrived(_remove);
      await change();
      hold.complete();
      expect(await out, isTrue, reason: 'the exercise was deleted, as A');
      expect(server.log.where(_remove).map((s) => s.who), [memberA]);
      expect(server.log.where(_list), isEmpty,
          reason: 'requireUploader() before the list (S1-R5): the list went '
              'out under the new session');
      expect(server.log.where((s) => s.who != memberA), isEmpty);
      expect(reported.map((f) => f.origin),
          ['CustomExerciseService.deleteExercise.cleanup']);
      expect('${reported.single.error}',
          allOf(contains(_path), contains('no longer signed in')));
      expect(svc.lastError, isNull);
    });
  }
}
