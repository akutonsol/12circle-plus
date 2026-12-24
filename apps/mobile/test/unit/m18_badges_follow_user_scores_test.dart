import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/scoring/data/score_engine.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/quiesce.dart';

// Mission 18 · MC-2 (completeness sweep): My Score's "Badges" count and the
// Badges tab missed a badge earned outside a workout.
//
// Badges are granted in the same `award_points` transaction that updates
// `user_scores` (035). The hero card (`myScoreProvider`) and the leaderboards
// follow `user_scores`; `myBadgeIdsProvider` watched only the signed-in user
// and the pull-to-refresh counter, and only a finished workout invalidated it.
// After a meal, a photo or any other award the hero read 100 points while
// Badges still read 0 until a pull-to-refresh. It now follows `user_scores`
// too (`user_badges` is not published for realtime; every grant comes with a
// `user_scores` change).
//
// Harness: coach_dashboard_follows_workouts_and_checkins_test.dart's ticker
// override; the engine is faked and counts its reads. MOCKED.
// HOW TO SEE IT FAIL: score_provider.dart from
// cplus-run/mission18/before_copies/mc2/ (failfirst/m18_mc2_prefix.log).

class _Engine extends Fake implements ScoreEngine {
  int badgeReads = 0;

  @override
  Future<Set<String>> myBadgeIds() async {
    badgeReads++;
    return const {};
  }
}

Future<int> _readsAfterTick(String table) async {
  final ticks = StreamController<int>();
  // Not awaited: with nothing listening, close() never completes.
  addTearDown(() => unawaited(ticks.close()));
  final engine = _Engine();
  final c = ProviderContainer(overrides: [
    currentUserProvider.overrideWithValue(null),
    scoreEngineProvider.overrideWithValue(engine),
    tableTickerProvider
        .overrideWith((ref, t) => t == table ? ticks.stream : Stream.value(0)),
  ]);
  addTearDown(c.dispose);
  c.listen(myBadgeIdsProvider, (_, __) {}, fireImmediately: true);
  // review_post PT-5: waited for by the reads themselves (quiesce), not by a
  // fixed 50 ms sleep, which machine load can cut short.
  await quiesce(() => engine.badgeReads, what: 'badge reads');
  expect(engine.badgeReads, 1, reason: 'premise: read once');
  ticks.add(1);
  await quiesce(() => engine.badgeReads, what: 'badge reads');
  return engine.badgeReads;
}

void main() {
  test('a user_scores change re-reads the member\'s badges', () async {
    expect(await _readsAfterTick('user_scores'), 2,
        reason: 'THE defect: a badge granted with points outside a workout '
            'stayed off Badges until a pull-to-refresh');
  });

  test('control: an unrelated table does not re-read them', () async {
    expect(await _readsAfterTick('messages'), 1);
  });
}
