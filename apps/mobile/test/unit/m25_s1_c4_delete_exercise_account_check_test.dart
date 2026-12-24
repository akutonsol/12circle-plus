import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S1 · C-4 (REVIEW_M24_COMBINED): `deleteExercise` awaits the
// coach's own voice-note lookup (`coach_exercise_media`, M24 PS-I4-05 (c))
// BEFORE the delete, and nothing checked the account between the two. If A
// signed out, or B signed in, while the lookup was out, the DELETE went out
// under the new token: RLS ("coaches manage own exercises", 005) matches 0
// rows, so nothing was lost, but "No exercise was deleted" was recorded as a
// failure. P0-FL-59d: for anyone but the account that started the action,
// nothing is sent.
//
// The fix follows this service's own convention for an account change after
// an await (`_accountChanged`: createExercise after its name check,
// clearCoachVoice after its read and after its removal): nothing is sent,
// the change is recorded once (a StateError "the signed-in account
// changed"), and the call answers false.
//
// The voice-file removal after a successful delete was already guarded:
// `_dropCoachVoice` asks nothing once its coach is not signed in
// (`requireUploader`). Those cases are pinned here, not changed.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). RLS is modelled for writes only as far as C-4 needs: a write by
// anyone but A matches no row. Arrivals are observed synchronously (no
// sleeps): the server logs a request before it awaits anything.
// HOW TO SEE IT FAIL: custom_exercise_service.dart from cplus-run/mission25/
// impl/S1/before/ (logs/C-4_before.log).

const _path = 'voice/$memberA/ex-1-1700000000000.m4a';

/// [CoachToolsServer] that also says when a request has ARRIVED.
class _Server extends CoachToolsServer {
  final _arrivals = <(bool Function(Sent), int, Completer<void>)>[];

  /// Completes once [n] requests matching [match] have been logged.
  Future<void> arrived(bool Function(Sent) match, [int n = 1]) {
    final c = Completer<void>();
    _arrivals.add((match, n, c));
    _check();
    return c.future;
  }

  void _check() {
    for (final (match, n, c) in _arrivals) {
      if (!c.isCompleted && log.where(match).length >= n) c.complete();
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

bool _lookup(Sent s) => s.table == 'coach_exercise_media' && s.method == 'GET';
bool _delete(Sent s) => s.table == 'custom_exercises' && s.method == 'DELETE';
bool _storage(Sent s) => s.path.startsWith('/storage/v1/');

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
    // RLS "coaches manage own exercises": nobody but A matches A's row.
    server.zeroRows = (s) => s.who != memberA;
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = CustomExerciseService()..lastError = 'stale';
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);
  final accountChanged = isA<StateError>().having(
      (e) => e.message, 'message', contains('the signed-in account changed'));

  /// Starts [start], runs [meanwhile] once a request matching [at] has
  /// arrived (it is held until then), releases it, and returns what [start]
  /// returned.
  Future<T> during<T>(Future<T> Function() start, bool Function(Sent) at,
      Future<void> Function() meanwhile) async {
    final hold = server.hold(at);
    final out = start();
    await server.arrived(at);
    await meanwhile();
    hold.complete();
    return out;
  }

  void expectNothingSentAfterTheLookup() {
    expect(server.log.where(_lookup), hasLength(1),
        reason: 'premise: the lookup went out');
    expect(server.log.first.who, memberA, reason: 'premise: as A');
    expect(server.writes, isEmpty,
        reason: 'C-4: the DELETE went out under the new session');
    expect(server.log.where(_storage), isEmpty);
    expect(server.log.where((s) => s.who != memberA), isEmpty,
        reason: 'nothing at all is sent for anyone but A');
  }

  void expectOneAccountChangeRecord() {
    expect(origins(), ['CustomExerciseService.deleteExercise'],
        reason: 'one record, and it is the account change: not "No exercise '
            'was deleted" from a DELETE sent as someone else');
    expect(reported.single.error, accountChanged);
    expect(svc.lastError, accountChanged);
    expect(identical(svc.lastError, svc.recordedError), isTrue,
        reason: 'already recorded: a caller does not record it again');
  }

  test('(a) control: the current account deletes, and its note is removed',
      () async {
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.log.map((s) => '${s.method} ${s.table} ${s.who}'), [
      'GET coach_exercise_media $memberA',
      'DELETE custom_exercises $memberA',
      'DELETE coach-media $memberA',
    ]);
    expect(server.log.last.json['prefixes'], [_path]);
    expect(svc.lastError, isNull);
    expect(reported, isEmpty);
  });

  test('(b) signed out while the lookup is out: no DELETE, no removal',
      () async {
    final ok = await during(() => svc.deleteExercise('ex-1'), _lookup, signOut);
    expect(ok, isFalse);
    expectNothingSentAfterTheLookup();
    expectOneAccountChangeRecord();
  });

  test('(c) A -> B while the lookup is out: nothing is sent with B\'s session',
      () async {
    final ok = await during(
        () => svc.deleteExercise('ex-1'), _lookup, () => signInAs(memberB));
    expect(ok, isFalse);
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    expectNothingSentAfterTheLookup();
    expectOneAccountChangeRecord();
  });

  test('control: a token refresh while the lookup is out is still A', () async {
    final ok =
        await during(() => svc.deleteExercise('ex-1'), _lookup, refreshSession);
    expect(ok, isTrue);
    expect(server.writes.map((s) => '${s.table} ${s.who}'),
        ['custom_exercises $memberA', 'coach-media $memberA']);
    expect(reported, isEmpty);
  });

  group('(d) the holder (MyExercisesNotifier; no screen calls it) is gone', () {
    test('disposed on A -> B while the lookup is out: nothing is sent as B',
        () async {
      final notifier = MyExercisesNotifier(svc);
      final ok = await during(() => notifier.delete('ex-1'), _lookup, () async {
        await signInAs(memberB);
        notifier.dispose(); // what the provider does on a switch
      });
      expect(ok, isFalse);
      expect(server.writes, isEmpty);
      expect(server.log.where((s) => s.who == memberB), isEmpty);
      expectOneAccountChangeRecord();
    });

    test(
        'control: disposed with A still signed in -> A\'s delete still goes '
        'out (as today) and nothing touches the disposed notifier', () async {
      final notifier = MyExercisesNotifier(svc);
      final ok = await during(() => notifier.delete('ex-1'), _lookup,
          () async => notifier.dispose());
      expect(ok, isTrue);
      expect(server.writes.map((s) => '${s.table} ${s.who}'),
          ['custom_exercises $memberA', 'coach-media $memberA']);
      expect(reported, isEmpty);
    });
  });

  group('(e) the lookup fails', () {
    setUp(() => server.failing = _lookup);

    test('pinned: the delete goes ahead and the lookup failure is recorded',
        () async {
      expect(await svc.deleteExercise('ex-1'), isTrue);
      expect(server.writes.map((s) => '${s.table} ${s.who}'),
          ['custom_exercises $memberA']);
      expect(origins(), ['CustomExerciseService.deleteExercise.cleanup']);
      expect(svc.lastError, isNull);
    });

    test('A -> B while the failing lookup is out: nothing is sent as B',
        () async {
      final ok = await during(
          () => svc.deleteExercise('ex-1'), _lookup, () => signInAs(memberB));
      expect(ok, isFalse);
      expectNothingSentAfterTheLookup();
      expectOneAccountChangeRecord();
    });
  });

  group('(f) a repeated delete', () {
    // The second DELETE of the same row matches nothing (it is gone).
    setUp(() {
      var deletes = 0;
      server.zeroRows =
          (s) => s.who != memberA || (_delete(s) && deletes++ > 0);
    });

    test(
        'pinned: one after the other -> two DELETEs, one removal, the second '
        'recorded as today', () async {
      expect(await svc.deleteExercise('ex-1'), isTrue);
      server.tables['coach_exercise_media']!.clear(); // on delete cascade
      expect(await svc.deleteExercise('ex-1'), isFalse);
      expect(server.log.where(_delete), hasLength(2));
      expect(server.log.where(_storage), hasLength(1));
      expect(server.writes.every((s) => s.who == memberA), isTrue);
      expect(origins(), ['CustomExerciseService.deleteExercise']);
      expect(svc.lastError, 'No exercise was deleted');
    });

    test('pinned: both at once -> two DELETEs as A, one removal', () async {
      final hold = server.hold(_lookup);
      final first = svc.deleteExercise('ex-1');
      final second = svc.deleteExercise('ex-1');
      await server.arrived(_lookup, 2);
      hold.complete();
      expect(
          await Future.wait([first, second]), unorderedEquals([true, false]));
      expect(server.log.where(_delete), hasLength(2));
      expect(server.log.where(_storage), hasLength(1));
      expect(server.writes.every((s) => s.who == memberA), isTrue);
      expect(origins(), ['CustomExerciseService.deleteExercise']);
    });
  });

  group('(g) the exercise is already gone (the DELETE matches 0 rows)', () {
    setUp(() => server.zeroRows = (s) => s.who != memberA || _delete(s));

    test('pinned: false, recorded once, the note is not removed (X2b)',
        () async {
      expect(await svc.deleteExercise('ex-1'), isFalse);
      expect(server.writes.map((s) => '${s.table} ${s.who}'),
          ['custom_exercises $memberA']);
      expect(server.log.where(_storage), isEmpty);
      expect(origins(), ['CustomExerciseService.deleteExercise']);
      expect(svc.lastError, 'No exercise was deleted');
    });

    test('pinned: and its overlay row with it -> the same', () async {
      server.tables.clear();
      expect(await svc.deleteExercise('ex-1'), isFalse);
      expect(server.log.where(_storage), isEmpty);
      expect(origins(), ['CustomExerciseService.deleteExercise']);
    });
  });

  group('a later await: the account changes while the DELETE is out', () {
    for (final (name, change) in [
      ('A -> B', () => signInAs(memberB)),
      ('signed out', signOut),
    ]) {
      test(
          '$name: the exercise was deleted as A; its note is not removed by '
          'anyone else (already guarded, pinned)', () async {
        final ok =
            await during(() => svc.deleteExercise('ex-1'), _delete, change);
        expect(ok, isTrue, reason: 'the DELETE went out, and answered, as A');
        expect(server.writes.map((s) => '${s.table} ${s.who}'),
            ['custom_exercises $memberA']);
        expect(server.log.where(_storage), isEmpty,
            reason: 'no storage request at all after the change');
        expect(origins(), ['CustomExerciseService.deleteExercise.cleanup']);
        expect('${reported.single.error}',
            allOf(contains(_path), contains('no longer signed in')));
        expect(svc.lastError, isNull);
      });
    }
  });
}
