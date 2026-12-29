import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 32 · LA-1 · item 6 (sweep_qa finding 6, class M27R B4-F4):
// challenge join after a lost answer.
//
// The `challenge_participants` insert commits, then the answer is lost
// (`http.ClientException`). `ChallengeNotifier.joinChallenge` answered false
// and re-read nothing (it re-read only when it had been replaced), and every
// caller re-reads only on `true`: Activity's list (`liveChallengesProvider`,
// never disposed) and the notifier fed from it kept showing Join for a
// member who had joined. Now a lost answer is followed by the re-read the
// notifier already makes after a replaced list, so both show what the
// server holds — for every caller (Activity, the challenge card, the detail
// screen). The caller still gets `false` and says what it said; a refusal
// the server answered reads nothing.
//
// The +25 points a lost-answer join never earns is C.5 #4: not touched.
//
// MOCKED: liveChallengeServiceProvider (a fake whose join commits to a fake
// store before the answer is lost, and whose reads answer that store), over
// support/row_checking_postgrest.dart for the signed-in member.
// HOW TO SEE IT FAIL: challenge_provider.dart at 39be922 (log
// eng_la1_6_before.*).

const _uid = '00000000-0000-4000-8000-00000032a106';

enum _Join { ok, lostAfterCommit, lostBeforeCommit, refused }

class _Service extends Fake implements LiveChallengeService {
  bool joined = false;
  _Join join = _Join.ok;
  int reads = 0;
  int joins = 0;

  @override
  Future<List<Challenge>> getActiveChallenges() async {
    reads++;
    return [_challenge(joined)];
  }

  @override
  Future<void> joinChallenge(String challengeId) async {
    joins++;
    switch (join) {
      case _Join.refused:
        throw const PostgrestException(
            message: 'permission denied', code: '42501');
      case _Join.lostBeforeCommit:
        throw http.ClientException('Connection refused');
      case _Join.lostAfterCommit:
        joined = true;
        throw http.ClientException(
            'Connection closed before full header was received');
      case _Join.ok:
        joined = true;
    }
  }
}

Challenge _challenge(bool joined) => Challenge(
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
      participantCount: joined ? 13 : 12,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: joined,
      coachName: '',
      emoji: '',
    );

void main() {
  final server = RowCheckingPostgrest(_uid);
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// A container as Activity holds it: the list and the notifier listened.
  Future<ProviderContainer> app(_Service svc) async {
    final c = ProviderContainer(
        overrides: [liveChallengeServiceProvider.overrideWithValue(svc)]);
    addTearDown(c.dispose);
    c.listen(liveChallengesProvider, (_, __) {});
    c.listen(challengeNotifierProvider, (_, __) {});
    await c.read(liveChallengesProvider.future);
    await pumpEventQueue();
    expect(c.read(challengeNotifierProvider).single.isJoined, isFalse,
        reason: 'premise: not joined');
    return c;
  }

  bool listJoined(ProviderContainer c) =>
      c.read(liveChallengesProvider).valueOrNull!.single.isJoined;

  test(
      'THE defect: the join landed but its answer was lost; the list is read '
      'again and shows it joined', () async {
    final svc = _Service();
    final c = await app(svc);
    final before = svc.reads;
    svc.join = _Join.lostAfterCommit;
    // M34 · ED: the error comes with this join (no shared field).
    final (:ok, :error) = await c
        .read(challengeNotifierProvider.notifier)
        .joinChallengeWithError('ch-1');
    await pumpEventQueue();
    expect(ok, isFalse, reason: 'unchanged: the caller is told it failed');
    expect(svc.joined, isTrue, reason: 'premise: the server holds the join');
    expect(reported.map((f) => f.origin), ['ChallengeNotifier.joinChallenge']);
    expect(error, isA<http.ClientException>());
    expect(svc.reads, before + 1,
        reason: 'THE defect (B4-F4 class): no re-read after a lost answer');
    expect(listJoined(c), isTrue,
        reason: "THE defect: Activity's list kept showing Join");
    expect(c.read(challengeNotifierProvider).single.isJoined, isTrue,
        reason: 'the notifier fed from that list shows it too');
  });

  test('control: a lost answer that did NOT land: read again, still Join',
      () async {
    final svc = _Service();
    final c = await app(svc);
    final before = svc.reads;
    svc.join = _Join.lostBeforeCommit;
    final ok =
        await c.read(challengeNotifierProvider.notifier).joinChallenge('ch-1');
    await pumpEventQueue();
    expect(ok, isFalse);
    expect(svc.reads, before + 1);
    expect(listJoined(c), isFalse,
        reason: "the server's truth: never shown as joined");
    expect(c.read(challengeNotifierProvider).single.isJoined, isFalse);
  });

  test('control: a refusal the server answered reads nothing, as today',
      () async {
    final svc = _Service();
    final c = await app(svc);
    final before = svc.reads;
    svc.join = _Join.refused;
    final ok =
        await c.read(challengeNotifierProvider.notifier).joinChallenge('ch-1');
    await pumpEventQueue();
    expect(ok, isFalse);
    expect(svc.joins, 1, reason: 'premise');
    expect(svc.reads, before, reason: 'no re-read after a refusal');
    expect(c.read(challengeNotifierProvider).single.isJoined, isFalse);
  });

  test('control: an answered join marks it joined, reading nothing itself',
      () async {
    final svc = _Service();
    final c = await app(svc);
    final before = svc.reads;
    final ok =
        await c.read(challengeNotifierProvider.notifier).joinChallenge('ch-1');
    await pumpEventQueue();
    expect(ok, isTrue);
    expect(c.read(challengeNotifierProvider).single.isJoined, isTrue);
    expect(svc.reads, before,
        reason: 'as before: the caller (Activity) re-reads on true');
  });
}
