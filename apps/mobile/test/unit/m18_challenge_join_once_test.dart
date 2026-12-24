import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 18 · MC-3 (completeness sweep): challenge Join.
//
//   * No in-flight guard: a double tap sent two inserts. The second's 23505
//     was taken as success, so the card added 1 to the participant count
//     twice ("Joined · 14 participants" for 13). Community's group join has
//     the guard (P0-FL-10 L3: `_inFlight`, null for an ignored tap); the
//     challenge notifier now has the same, and the callers ignore null.
//   * "Already joined" was read from the error TEXT: any failure whose text
//     mentioned "duplicate" or "unique" was shown as joined. It is read from
//     the code (23505), as live_community_service.dart reads it.
//
// Harness: the notifier over a held fake service; the service over the shared
// signed-in fake (support/row_checking_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: challenge_provider.dart and live_challenge_service.dart
// from cplus-run/mission18/before_copies/mc3/ (failfirst/m18_mc3_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000018a3';

class _Service extends Fake implements LiveChallengeService {
  int joins = 0;
  Completer<void>? hold;

  @override
  Future<void> joinChallenge(String challengeId) async {
    joins++;
    if (hold != null) await hold!.future;
  }
}

Challenge _challenge(int participants) => Challenge(
      id: 'ch-1',
      title: 'Squat month',
      description: '',
      type: ChallengeType.workout,
      status: ChallengeStatus.active,
      startDate: DateTime(2026, 12, 1),
      endDate: DateTime(2026, 12, 31),
      targetValue: 10,
      unit: 'workouts',
      myProgress: 0,
      participantCount: participants,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: false,
      coachName: '',
      emoji: '',
    );

/// Answers the participant insert with [error] (a PostgREST error body).
class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  Map<String, Object?>? error;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final e = error;
    if (e != null &&
        request.method == 'POST' &&
        request.url.path.endsWith('/challenge_participants')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(e))), 409,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

final _server = _Server();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(_server);
  });

  setUp(() {
    _server.reset();
    _server.error = null;
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  group('the notifier', () {
    test('a second Join while the first is on the wire sends nothing',
        () async {
      final svc = _Service()..hold = Completer<void>();
      final n = ChallengeNotifier([_challenge(12)], svc);
      addTearDown(n.dispose);
      final first = n.joinChallenge('ch-1');
      final second = n.joinChallenge('ch-1');
      svc.hold!.complete();
      expect(await first, isTrue);
      expect(await second, isNull, reason: 'ignored, as a group join is');
      expect(svc.joins, 1, reason: 'THE defect: two inserts');
      expect(n.state.single.participantCount, 13,
          reason: 'THE defect: "14 participants" for 13');
    });

    test('control: a Join after the first has answered is sent', () async {
      final svc = _Service();
      final n = ChallengeNotifier([_challenge(12)], svc);
      addTearDown(n.dispose);
      expect(await n.joinChallenge('ch-1'), isTrue);
      expect(await n.joinChallenge('ch-1'), isTrue);
      expect(svc.joins, 2);
    });
  });

  group('the service', () {
    test('an "already joined" answer (23505) is a join', () async {
      _server.error = {
        'code': '23505',
        'message': 'duplicate key value violates unique constraint',
        'details': null,
        'hint': null,
      };
      await LiveChallengeService().joinChallenge('ch-1');
    });

    test('another failure that mentions "unique" is not taken as a join',
        () async {
      _server.error = {
        'code': '42501',
        'message': 'permission denied: unique participant policy',
        'details': null,
        'hint': null,
      };
      await expectLater(LiveChallengeService().joinChallenge('ch-1'),
          throwsA(isA<PostgrestException>()),
          reason: 'THE defect: read from the text, it was shown as joined');
    });
  });
}
