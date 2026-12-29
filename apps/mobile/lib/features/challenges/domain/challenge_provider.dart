import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../auth/domain/auth_provider.dart';
import '../../dashboard/domain/still_reading.dart' show heldFor, ownedRead;
import '../data/challenge_service.dart';
import '../data/live_challenge_service.dart';
import '../data/models/challenge_model.dart';

final challengeServiceProvider = Provider<ChallengeService>((ref) => ChallengeService());
final liveChallengeServiceProvider = Provider<LiveChallengeService>((ref) => LiveChallengeService());

/// Who is signed in, by id: a token refresh or a profile edit is the same
/// member, so it neither drops the list nor closes the open challenge.
final _signedInUid = Provider<String?>(
    (ref) => ref.watch(currentUserProvider.select((u) => u?.id)));

/// The challenge the member opened (their progress, joined, "You" on the
/// board). Cleared when the signed-in member changes (P0-FL-57a).
final selectedChallengeProvider = StateProvider<Challenge?>((ref) {
  ref.watch(_signedInUid);
  return null;
});
final selectedChallengeTabProvider = StateProvider<int>((ref) => 0);

// ── Live challenges from Supabase ─────────────────────────────────────────────
final liveChallengesProvider = FutureProvider<List<Challenge>>((ref) async {
  // By id, and marked as theirs: progress and "joined" are this member's.
  final uid = ref.watch(_signedInUid);
  final svc = ref.watch(liveChallengeServiceProvider);
  return ownedRead(uid, svc.getActiveChallenges);
});

class ChallengeNotifier extends StateNotifier<List<Challenge>> {
  final LiveChallengeService _svc;
  ChallengeNotifier(super.state, this._svc,
      {void Function()? landedAfterReplaced})
      : _landedAfterReplaced = landedAfterReplaced ?? _noop;

  /// M26 · FOLLOW3: a join answered after this list was replaced
  /// (A -> B -> A). The one that replaced it may have read before the join
  /// landed. Also after a failure: it may be stored all the same.
  /// M32 · LA-1: also called, this list still in place, when a join's answer
  /// was lost: it reads the joining member's list again (their generation).
  final void Function() _landedAfterReplaced;

  static void _noop() {}

  /// Whether this member's list has been read. Until it has, an empty [state]
  /// is not "no challenges" (P0-FL-57a).
  bool hasLoaded = false;

  void initialize(List<Challenge> challenges) {
    hasLoaded = true;
    state = challenges;
  }

  /// Challenges whose join is on the wire right now.
  final _inFlight = <String>{};

  /// True once joined, false when the join failed, null when the tap was
  /// ignored: [joinChallengeWithError] without the error.
  Future<bool?> joinChallenge(String challengeId) async =>
      (await joinChallengeWithError(challengeId)).ok;

  /// The join, with the error of THIS join when it failed (null otherwise),
  /// for the caller's next-step hint (connection or not).
  ///
  /// M34 · ED: the error was one `lastJoinError` field shared by every join,
  /// while joins on two challenges can be on the wire at once ([_inFlight] is
  /// per challenge): a lost answer on one read the other's refusal.
  ///
  /// `ok` is true once joined, false when the join failed. M18 · MC-3: null
  /// when the tap was ignored because this challenge's join is still in
  /// flight, as a group join (P0-FL-10 L3, `GroupNotifier`): a double tap
  /// sent two inserts and counted the member twice. The first tap's result is
  /// the one the caller reports.
  Future<({bool? ok, Object? error})> joinChallengeWithError(
      String challengeId) async {
    if (!_inFlight.add(challengeId)) return (ok: null, error: null);
    var lost = false;
    try {
      await _svc.joinChallenge(challengeId);
    } catch (e, st) {
      // P0-FL-53b · a failed join was swallowed unrecorded.
      reportError('ChallengeNotifier.joinChallenge', e, st);
      // M32 · LA-1 (M27R B4-F4 class): an answer that was lost may hide a
      // join: the member's list is read again (below), so Activity and this
      // list show what the server holds. The caller is still told it failed;
      // a refusal the server answered reads nothing.
      lost = isNetworkFailure(e);
      return (ok: false, error: e);
    } finally {
      _inFlight.remove(challengeId);
      if (!mounted || lost) _landedAfterReplaced();
    }
    // P0-FL-57a · the join was made, but another member has signed in since:
    // this list is gone and theirs is not marked joined.
    if (!mounted) return (ok: true, error: null);
    state = state.map((c) {
      if (c.id != challengeId) return c;
      return Challenge(
        id: c.id, title: c.title, description: c.description,
        type: c.type, status: c.status, startDate: c.startDate,
        endDate: c.endDate, targetValue: c.targetValue, unit: c.unit,
        myProgress: c.myProgress, participantCount: c.participantCount + 1,
        leaderboard: c.leaderboard, rewards: c.rewards, badges: c.badges,
        isJoined: true, coachName: c.coachName, emoji: c.emoji,
      );
    }).toList();
    return (ok: true, error: null);
  }

  Future<void> updateProgress(String challengeId, double progress) async {
    await _svc.updateProgress(challengeId, progress);
    if (!mounted) return; // another member has signed in since
    state = state.map((c) {
      if (c.id != challengeId) return c;
      return Challenge(
        id: c.id, title: c.title, description: c.description,
        type: c.type, status: c.status, startDate: c.startDate,
        endDate: c.endDate, targetValue: c.targetValue, unit: c.unit,
        myProgress: progress, participantCount: c.participantCount,
        leaderboard: c.leaderboard, rewards: c.rewards, badges: c.badges,
        isJoined: c.isJoined, coachName: c.coachName, emoji: c.emoji,
      );
    }).toList();
  }
}

/// The signed-in member's challenges. P0-FL-57a · it was built once for the
/// app's lifetime, so the next member was shown the last one's joined state
/// and progress until their own read landed — for good if it failed. A
/// different member (or nobody) gets a new, empty notifier; the old one is
/// disposed, so nothing still in flight for it can land in the new one.
final challengeNotifierProvider = StateNotifierProvider<ChallengeNotifier, List<Challenge>>((ref) {
  final uid = ref.watch(_signedInUid);
  final svc = ref.watch(liveChallengeServiceProvider);
  final app = ref.container;
  final notifier = ChallengeNotifier([], svc,
      landedAfterReplaced: () => refreshForAccount(
          app, uid, (live) => live.invalidate(liveChallengesProvider)));
  // Populate notifier from live DB data as soon as it loads -- this member's
  // rows only (P0-FL-59f): a list invalidated while the change of account is
  // still unflushed is AsyncData of the last member's.
  ref.listen<AsyncValue<List<Challenge>>>(
    liveChallengesProvider,
    (_, next) => heldFor(uid, next)
        .whenData(notifier.initialize),
    fireImmediately: true,
  );
  return notifier;
});

final activeChallengesProvider = Provider<List<Challenge>>((ref) {
  return ref.watch(challengeNotifierProvider).where((c) => c.status == ChallengeStatus.active).toList();
});

final upcomingChallengesProvider = Provider<List<Challenge>>((ref) {
  return ref.watch(challengeNotifierProvider).where((c) => c.status == ChallengeStatus.upcoming).toList();
});

final completedChallengesProvider = Provider<List<Challenge>>((ref) {
  return ref.watch(challengeNotifierProvider).where((c) => c.status == ChallengeStatus.completed).toList();
});
