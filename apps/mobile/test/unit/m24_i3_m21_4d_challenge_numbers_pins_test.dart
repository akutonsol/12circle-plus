import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 24 · M21-4d (test only): the gaps FIX_REVIEW_M21 (M21-4) left in
// m21_challenge_non_finite_numbers_test, which runs signed out.
//
//   * the signed-in member's OWN participation holding "NaN": the list still
//     loads, they are still joined, their progress reads 0, and it is recorded;
//   * in a small challenge, leaderboard ties keep the read's order (by
//     participant id). In a large one this is not guaranteed: the whole
//     participant list is sorted, and Dart's List.sort is a stable insertion
//     sort only for short lists (up to 33 elements in this SDK; its comment
//     says 32: dart-sdk lib/internal/sort.dart) and an unstable quicksort
//     above. No tie rule is set for the leaderboard (M24 FX · REVIEW_I3_AB
//     AB-6; a tie order is an owner decision);
//   * `challenges.target_value` "Infinity" / "-Infinity" read as the default
//     target, 100, and are recorded (only "NaN" was covered);
//   * a finite numeric string ("12.5", "5000") is read as its value, silently.
//
// Each pins current, correct behaviour: none is a fail-first test. Mutants on
// `_finiteOrNull` and the member's progress read must fail here (notes.md).
//
// MOCKED: a fake PostgREST over RowCheckingPostgrest's seeded session, which
// honours `user_id=eq.` on challenge_participants; signed in.

const _me = '00000000-0000-4000-8000-0000000024d4';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_me);

  Object? target = 5000;
  final rows = <Map<String, Object?>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method == 'GET' && path.endsWith('/rest/v1/challenges')) {
      return _ok([
        {
          'id': 'ch-1',
          'title': 'Ten thousand',
          'description': '',
          'type': 'steps',
          'status': 'active',
          'target_value': target,
          'unit': 'steps',
        }
      ], request);
    }
    if (request.method == 'GET' &&
        path.endsWith('/rest/v1/challenge_participants')) {
      final user =
          request.url.queryParameters['user_id']?.replaceFirst('eq.', '');
      return _ok([
        for (final r in rows)
          if (user == null || r['user_id'] == user) r
      ], request);
    }
    return super.send(request);
  }

  http.StreamedResponse _ok(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

Map<String, Object?> _row(String id, String user, Object? progress) => {
      'id': id,
      'challenge_id': 'ch-1',
      'user_id': user,
      'current_progress': progress,
    };

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server
      ..target = 5000
      ..rows.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);

  test('the member\'s own progress of "NaN": loads, joined, reads 0, recorded',
      () async {
    server.rows.addAll([_row('p-1', 'u-a', 40), _row('p-2', _me, 'NaN')]);

    final list = await LiveChallengeService().getActiveChallenges();

    expect(list, hasLength(1), reason: 'the list still loads');
    final c = list.single;
    expect(c.isJoined, isTrue, reason: 'the row exists: they joined');
    expect(c.myProgress, 0.0, reason: 'a bad own value reads as absent');
    expect(c.participantCount, 2);
    expect(c.leaderboard.map((e) => (e.userId, e.score, e.isMe)),
        [('u-a', 40, false), (_me, 0, true)]);
    expect(origins(), contains('LiveChallengeService.nonFiniteNumber'));
    expect(reported.every((f) => '${f.error}'.contains('current_progress')),
        isTrue,
        reason: 'what is recorded names the column, nothing else');
  });

  // AB-6: 5 participants, well within List.sort's stable range; this pins
  // the small-challenge order only, not a tie rule.
  test(
      'in a small challenge, ties keep the read\'s order '
      '(by participant id)', () async {
    server.rows.addAll([
      _row('p-1', 'u-a', 40),
      _row('p-2', 'u-b', 40),
      _row('p-3', _me, 40),
      _row('p-4', 'u-c', 55),
      _row('p-5', 'u-d', 40),
    ]);

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.leaderboard.map((e) => (e.rank, e.userId)), [
      (1, 'u-c'),
      (2, 'u-a'),
      (3, 'u-b'),
      (4, _me),
      (5, 'u-d'),
    ]);
    expect(reported, isEmpty);
  });

  for (final bad in ['Infinity', '-Infinity']) {
    test('a challenge target of "$bad" reads as the default target, recorded',
        () async {
      server
        ..target = bad
        ..rows.add(_row('p-1', 'u-a', 40));

      final list = await LiveChallengeService().getActiveChallenges();

      expect(list, hasLength(1), reason: 'the list still loads');
      final c = list.single;
      expect(c.targetValue, 100);
      expect(c.leaderboard.single.progress, 0.4,
          reason: 'the board reads against the default target too');
      expect(origins(), ['LiveChallengeService.nonFiniteNumber']);
      expect('${reported.single.error}', contains('challenges.target_value'));
    });
  }

  test('a finite numeric string reads as its value, and nothing is recorded',
      () async {
    server
      ..target = '5000'
      ..rows.addAll([_row('p-1', 'u-a', 40), _row('p-2', _me, '12.5')]);

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.targetValue, 5000);
    expect(c.myProgress, 12.5);
    expect(c.isJoined, isTrue);
    final mine = c.leaderboard.singleWhere((e) => e.isMe);
    expect(mine.score, 12);
    expect(mine.progress, 12.5 / 5000);
    expect(c.leaderboard.map((e) => e.userId), ['u-a', _me]);
    expect(reported, isEmpty);
  });
}
