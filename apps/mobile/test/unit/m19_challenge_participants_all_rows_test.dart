import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 19 · core sweep MP-3 · challenge participant counts and
// leaderboards were computed from at most 1000 unordered rows.
//
// getActiveChallenges read every participant of every active challenge in
// one request, with no order and no paging. PostgREST answers at most
// `max_rows` (1000) rows, in no particular order, without an error — so past
// 1000 rows a card's "N participants" was short and its top 10 could leave
// out the actual leader. (Rows only grow: nothing moves a challenge off
// 'active', OD-M18-77.) It now reads every row, ordered by id, with
// readAllRows (C-APP-04), as COM-3 does for group memberships.
//
// MOCKED: a fake PostgREST that answers `challenge_participants` like the
// hosted one — at most 1000 rows per request, honouring order / offset /
// limit, and in insertion order when no order is asked for; signed out (the
// member's own participation is a separate read, not under test).
// HOW TO SEE IT FAIL: live_challenge_service.dart from
// cplus-run/mission19/before_copies/mp3/.

const _maxRows = 1000;

class _Server extends http.BaseClient {
  final participants = <Map<String, Object?>>[];
  final participantQueries = <Map<String, String>>[];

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
          'target_value': 5000,
          'unit': 'steps',
        }
      ], request);
    }
    if (path.endsWith('/rest/v1/challenge_participants')) {
      final q = request.url.queryParameters;
      participantQueries.add(q);
      var rows = [...participants];
      final order = q['order'];
      if (order != null) {
        final keys = order.split(',').map((k) => k.split('.')).toList();
        rows.sort((a, b) {
          for (final k in keys) {
            final c = '${a[k[0]]}'.compareTo('${b[k[0]]}');
            if (c != 0) return k.contains('desc') ? -c : c;
          }
          return 0;
        });
      }
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
      rows =
          rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
      return _json(rows, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  final server = _Server();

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
    server.participants.clear();
    server.participantQueries.clear();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  String pad(int i) => i.toString().padLeft(5, '0');

  test(
      '1500 participants: the count is 1500 and the leader, stored last, '
      'leads the board', () async {
    // Insertion order: the leader is the 1500th row, so an unordered,
    // unpaged read (the first 1000) never sees them.
    for (var i = 0; i < 1499; i++) {
      server.participants.add({
        'id': 'p-${pad(1499 - i)}',
        'challenge_id': 'ch-1',
        'user_id': 'u-${pad(i)}',
        'current_progress': 100 + i % 50,
      });
    }
    server.participants.add({
      'id': 'p-00000',
      'challenge_id': 'ch-1',
      'user_id': 'u-leader',
      'current_progress': 4900,
    });
    final list = await LiveChallengeService().getActiveChallenges();
    final c = list.single;
    expect(c.participantCount, 1500,
        reason: 'THE defect: the count stopped at the 1000-row cap');
    expect(c.leaderboard.first.userId, 'u-leader',
        reason: 'THE defect: the leader was outside the rows read');
    expect(c.leaderboard.first.score, 4900);
    expect(c.leaderboard, hasLength(10));
    expect(
        server.participantQueries
            .every((q) => '${q['order']}'.startsWith('id.asc')),
        isTrue,
        reason: 'pages are ordered by a unique key, or they overlap or skip');
  });

  test('control: a small challenge reads as before, in one request', () async {
    server.participants.addAll([
      {
        'id': 'p-1',
        'challenge_id': 'ch-1',
        'user_id': 'u-a',
        'current_progress': 10
      },
      {
        'id': 'p-2',
        'challenge_id': 'ch-1',
        'user_id': 'u-b',
        'current_progress': 30
      },
    ]);
    final c = (await LiveChallengeService().getActiveChallenges()).single;
    expect(c.participantCount, 2);
    expect(c.leaderboard.map((e) => e.userId), ['u-b', 'u-a']);
    expect(server.participantQueries, hasLength(1));
  });
}
