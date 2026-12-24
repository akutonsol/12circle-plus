import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 21 · F-01 · one non-finite number broke the challenge list for
// every member.
//
// `challenges.target_value` and `challenge_participants.current_progress`
// are Postgres `numeric`, which stores 'NaN' and (PG 14+) 'Infinity'. JSON
// has no such number, so PostgREST sends them as the strings "NaN" /
// "Infinity". The service cast each value `as num?`: a string threw inside the
// map, and getActiveChallenges reported and rethrew — Challenges, What's On
// and Activity all failed for everyone, because the read takes every
// participant of every active challenge. A member can write such a value into
// their own participation on QA (001's FOR ALL own-row policy; 239 is local).
//
// A value that is not a finite number now reads as absent (progress 0, target
// the existing default), and the bad value is recorded, not hidden.
//
// MOCKED: a fake PostgREST, as m19_challenge_participants_all_rows_test;
// signed out (the member's own participation is a separate read).
// HOW TO SEE IT FAIL: live_challenge_service.dart from
// cplus-run/mission21/before_copies/fix5_F01/.

class _Server extends http.BaseClient {
  Object? target = 5000;
  final participants = <Map<String, Object?>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/rest/v1/challenges')) {
      return _json([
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
    if (path.endsWith('/rest/v1/challenge_participants')) {
      return _json(participants, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: const FlutterAuthClientOptions(
          localStorage: EmptyLocalStorage(), detectSessionInUri: false),
      debug: false,
    );
  });

  setUp(() {
    server
      ..target = 5000
      ..participants.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Map<String, Object?> row(String user, Object? progress) => {
        'id': 'p-$user',
        'challenge_id': 'ch-1',
        'user_id': user,
        'current_progress': progress,
      };

  for (final bad in ['NaN', 'Infinity', '-Infinity']) {
    test('a participant progress of "$bad" does not fail the list', () async {
      server.participants.addAll([row('u-a', 40), row('u-bad', bad)]);

      final list = await LiveChallengeService().getActiveChallenges();

      expect(list, hasLength(1),
          reason: 'THE defect: one bad row failed the read for every member');
      final c = list.single;
      expect(c.participantCount, 2);
      expect(c.leaderboard.first.userId, 'u-a');
      final badEntry = c.leaderboard.singleWhere((e) => e.userId == 'u-bad');
      expect(badEntry.score, 0);
      expect(badEntry.progress, 0);
      expect(reported.map((f) => f.origin),
          contains('LiveChallengeService.nonFiniteNumber'),
          reason: 'the bad value is recorded, not hidden');
    });
  }

  test('a challenge target of "NaN" reads as the default target', () async {
    server
      ..target = 'NaN'
      ..participants.add(row('u-a', 40));

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.targetValue, 100);
    expect(reported.map((f) => f.origin),
        contains('LiveChallengeService.nonFiniteNumber'));
  });

  test('control: ordinary numbers read as before and nothing is reported',
      () async {
    server.participants.addAll([row('u-a', 40), row('u-b', 2500.5)]);

    final c = (await LiveChallengeService().getActiveChallenges()).single;

    expect(c.targetValue, 5000);
    expect(c.leaderboard.map((e) => e.userId), ['u-b', 'u-a']);
    expect(c.leaderboard.first.score, 2500);
    expect(reported, isEmpty);
  });
}
