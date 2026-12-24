import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../auth/domain/auth_provider.dart';
import '../../dashboard/domain/still_reading.dart' show readAsClientPageOwner;
import '../data/score_engine.dart';
import '../../../core/realtime/realtime.dart';

final scoreEngineProvider = Provider<ScoreEngine>((ref) => ScoreEngine());

/// Bumped after an award so the dashboards refresh.
final scoreRefreshProvider = StateProvider<int>((ref) => 0);

final myScoreProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  ref.watch(currentUserProvider);
  ref.watch(scoreRefreshProvider);
  watchTableChanges(ref, 'user_scores'); // live: re-fetch on any score change
  return ref.watch(scoreEngineProvider).myScore();
});

final recentScoreEventsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider);
  ref.watch(scoreRefreshProvider);
  watchTableChanges(ref, 'score_events');
  return ref.watch(scoreEngineProvider).recentEvents();
});

final allBadgesProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  return ref.watch(scoreEngineProvider).allBadges();
});

final myBadgeIdsProvider = FutureProvider<Set<String>>((ref) async {
  ref.watch(currentUserProvider);
  ref.watch(scoreRefreshProvider);
  // M18 · MC-2: badges are granted in the award that changes user_scores
  // (035); only a finished workout re-read them, so a badge earned otherwise
  // stayed off Badges while the hero showed the new total. (user_badges is
  // not published for realtime.)
  watchTableChanges(ref, 'user_scores');
  return ref.watch(scoreEngineProvider).myBadgeIds();
});

// The leaderboards follow user_scores like myScoreProvider does. They watched
// only scoreRefreshProvider -- bumped by pull-to-refresh on the My Score tab --
// so after points were earned the hero card showed the new total while the
// member's own leaderboard row and rank kept the old one for the session.
final globalLeaderboardProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(scoreRefreshProvider);
  watchTableChanges(ref, 'user_scores');
  return ref.watch(scoreEngineProvider).leaderboardGlobal();
});

/// Coach group leaderboard for a given coach id.
final coachLeaderboardProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((ref, coachId) async {
  ref.watch(scoreRefreshProvider);
  watchTableChanges(ref, 'user_scores');
  return ref.watch(scoreEngineProvider).leaderboardCoach(coachId);
});

/// A specific client's score (for coach analytics).
///
/// P0-FL-59f: read for the signed-in coach, and not kept after the client page
/// that shows it: its card reads the held value, so one kept from the previous
/// coach was this one's until (and unless) their own read answered.
final clientScoreProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>?, String>((ref, clientId) async {
  readAsClientPageOwner(ref, clientId);
  ref.watch(scoreRefreshProvider);
  watchTableChanges(ref, 'user_scores');
  return ref.watch(scoreEngineProvider).clientScore(clientId);
});

/// This month's points from a `user_scores` row: 0 when the row's period is an
/// earlier month.
///
/// `current_cycle_score` resets only on the next award (`award_points`, 035),
/// so on the 1st — until the member earned something — Home, the Score screen
/// and the AI insight showed LAST month's total as "This month", while the
/// leaderboard, which filters `current_period = to_char(now(), 'YYYY-MM')`,
/// already left them out. The period is the server's: a UTC `YYYY-MM`.
int cycleScoreOf(Map<String, dynamic>? s, {DateTime? now}) {
  if (s == null) return 0;
  final n = (now ?? DateTime.now()).toUtc();
  final period = '${n.year.toString().padLeft(4, '0')}-${n.month.toString().padLeft(2, '0')}';
  final p = s['current_period'] as String?;
  if (p != null && p != period) return 0;
  return (s['current_cycle_score'] as num?)?.toInt() ?? 0;
}
