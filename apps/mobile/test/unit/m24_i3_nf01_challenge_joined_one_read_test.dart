import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 24 · M23-NF-01 (the F-09 residual; FIX_REVIEW_P3_CL §5, option (b)).
//
// getActiveChallenges read `challenge_participants` twice: the member's own
// rows (for "joined" and their progress), then every participant (for the
// count and the leaderboard). A join that landed between the two reads — the
// member on a second device — was counted and put on the board, while the
// same challenge said "not joined". Tapping Join then answered 23505, and the
// notifier's +1 counted the member a second time.
//
// "Joined" and the member's progress are now read from the one all-participant
// read, as groups take both from one membership read: the snapshot agrees with
// itself, and the existing +1 on 23505 is then always right. (The triage's
// "mark joined without +1" is NOT what this does: that undercounts.)
//
// MOCKED: a fake PostgREST that keeps the participant rows and applies a join
// right after a given participant read, honouring `user_id=eq.` and
// `challenge_id=in.`; signed in (RowCheckingPostgrest's seeded session).
// HOW TO SEE IT FAIL: live_challenge_service.dart from
// cplus-run/mission24/impl/I3_AB/before/.

const _me = '00000000-0000-4000-8000-0000000024f1';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_me);

  final rows = <Map<String, Object?>>[];

  /// A join that lands right after the participant read numbered [landsAfter]
  /// (1 = the first) has been answered.
  Map<String, Object?>? join;
  int landsAfter = 1;
  int participantReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method == 'GET' && path.endsWith('/rest/v1/challenges')) {
      return _ok([
        {
          'id': 'ch-1',
          'title': 'Squat month',
          'description': '',
          'type': 'workout',
          'status': 'active',
          'target_value': 10,
          'unit': 'workouts',
        }
      ], request);
    }
    if (request.method == 'GET' &&
        path.endsWith('/rest/v1/challenge_participants')) {
      final q = request.url.queryParameters;
      final user = q['user_id']?.replaceFirst('eq.', '');
      final answer = [
        for (final r in rows)
          if (user == null || r['user_id'] == user) {...r}
      ];
      participantReads++;
      final j = join;
      if (j != null && participantReads == landsAfter) {
        rows.add(j);
        join = null;
      }
      return _ok(answer, request);
    }
    return super.send(request);
  }

  http.StreamedResponse _ok(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

Map<String, Object?> _row(String id, String user, num progress) => {
      'id': id,
      'challenge_id': 'ch-1',
      'user_id': user,
      'current_progress': progress,
    };

/// Whether [c] agrees with itself about the member: joined exactly when the
/// member is on its board, and counted exactly when joined.
void _expectOneSnapshot(Challenge c, {required int others}) {
  expect(c.isJoined, c.leaderboard.any((e) => e.isMe),
      reason: 'THE defect: on the board and counted, but "not joined"');
  expect(c.participantCount, others + (c.isJoined ? 1 : 0),
      reason: 'the member is counted exactly when joined');
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server
      ..rows.clear()
      ..join = null
      ..landsAfter = 1
      ..participantReads = 0;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  test('THE defect: a join landing after the first participant read', () async {
    server
      ..rows.add(_row('p-1', 'u-a', 4))
      ..join = _row('p-2', _me, 0)
      ..landsAfter = 1;

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    _expectOneSnapshot(c, others: 1);
    expect(reported, isEmpty);
  });

  test('a join landing after the read: not joined, and not counted', () async {
    // What one read sees: the join is not there yet. The notifier's +1 on the
    // 23505 that a Join tap then meets makes the count true (F-09).
    server
      ..rows.add(_row('p-1', 'u-a', 4))
      ..join = _row('p-2', _me, 0)
      ..landsAfter = 1;

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(server.participantReads, 1,
        reason: 'one read of challenge_participants: one snapshot');
    expect(c.isJoined, isFalse);
    expect(c.participantCount, 1);
  });

  test('control: a member who has joined is joined, with their progress',
      () async {
    server.rows.addAll([
      _row('p-1', 'u-a', 4),
      _row('p-2', _me, 7),
      _row('p-3', 'u-b', 9),
    ]);

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.isJoined, isTrue);
    expect(c.myProgress, 7.0);
    expect(c.participantCount, 3);
    expect(c.leaderboard.map((e) => (e.userId, e.isMe)),
        [('u-b', false), (_me, true), ('u-a', false)]);
    _expectOneSnapshot(c, others: 2);
  });

  test('control: a member who has not joined is not, and has no progress',
      () async {
    server.rows.addAll([_row('p-1', 'u-a', 4), _row('p-3', 'u-b', 9)]);

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.isJoined, isFalse,
        reason: 'another member\'s row is not this member\'s');
    expect(c.myProgress, 0.0);
    expect(c.participantCount, 2);
    _expectOneSnapshot(c, others: 2);
  });

  test('control: no participants at all', () async {
    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.isJoined, isFalse);
    expect(c.myProgress, 0.0);
    expect(c.participantCount, 0);
    expect(c.leaderboard, isEmpty);
  });
}
