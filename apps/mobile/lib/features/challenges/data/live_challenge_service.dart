import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/read_all_rows.dart';
import '../../scoring/data/score_engine.dart';
import 'models/challenge_model.dart';

/// M18 BK-3 · a challenge's status, read from the member's calendar days.
///
/// Every live row was built `active`, and nothing moves `challenges.status`
/// off 'active', so an ended challenge was offered for Join with "-1 days
/// left" and the Upcoming and Completed tabs were always empty. As the sample
/// service already encodes it: before the start day is upcoming, after the end
/// day is completed, and the start and end days themselves are active.
/// M21 · F-01: a `numeric` column as a finite double, or null.
///
/// Postgres `numeric` stores 'NaN' and 'Infinity', which JSON cannot carry as
/// numbers, so PostgREST sends them as strings. Cast `as num?`, one such value
/// threw inside the list's map and failed the whole challenge read for every
/// member. It now reads as absent, and the value is recorded, not hidden.
double? _finiteOrNull(Object? v, String what) {
  if (v == null) return null;
  final d = v is num ? v.toDouble() : (v is String ? double.tryParse(v) : null);
  if (d != null && d.isFinite) return d;
  reportError('LiveChallengeService.nonFiniteNumber',
      StateError('$what is not a finite number: $v'));
  return null;
}

@visibleForTesting
ChallengeStatus challengeStatusOn(DateTime start, DateTime end, DateTime now) {
  DateTime day(DateTime t) {
    final l = t.toLocal();
    return DateTime(l.year, l.month, l.day);
  }

  final today = day(now);
  if (today.isBefore(day(start))) return ChallengeStatus.upcoming;
  if (day(end).isBefore(today)) return ChallengeStatus.completed;
  return ChallengeStatus.active;
}

class LiveChallengeService {
  final _db = Supabase.instance.client;

  /// Throws on a failed read. Every reader states a failure — Challenges'
  /// own F-15 state, What's On and Activity — and the `[]` this returned
  /// instead reached all three as "No challenges here".
  Future<List<Challenge>> getActiveChallenges() async {
    try {
      final uid = _db.auth.currentUser?.id;
      final data = await _db
          .from('challenges')
          .select()
          .eq('status', 'active')
          .order('created_at', ascending: false);
      if ((data as List).isEmpty) return [];

      final challengeIds = data.map((c) => c['id'] as String).toList();

      // M19 · MP-3: one unordered read stopped at PostgREST's 1000-row cap
      // without a sign, so counts were short and a leader could be missing.
      // Every row, a page at a time, ordered by the unique id (C-APP-04).
      final allParticipants = await readAllRows(() => _db.from('challenge_participants')
          .select('id, challenge_id, user_id, current_progress')
          .inFilter('challenge_id', challengeIds)
          .order('id', ascending: true));

      return data.map<Challenge>((c) {
        final id = c['id'] as String;
        final participants = allParticipants.where((p) => p['challenge_id'] == id).toList();
        // M24 · M23-NF-01: the member's own row comes from the same read as
        // the count and the board. It was a second read made just before, so
        // a join landing between the two (a second device) was counted and on
        // the board while "not joined" — and a Join tap's 23505 then counted
        // it again. One read is one snapshot, as groups read theirs.
        final myEntry = uid == null
            ? null
            : participants.where((p) => p['user_id'] == uid).firstOrNull;
        final target = _finiteOrNull(c['target_value'], 'challenges.target_value') ?? 100;
        final myProgress = _finiteOrNull(
                myEntry?['current_progress'], 'challenge_participants.current_progress') ??
            0;
        final start = c['start_date'] != null ? DateTime.parse(c['start_date']) : DateTime.now();
        final end = c['end_date'] != null ? DateTime.parse(c['end_date']) : DateTime.now().add(const Duration(days: 30));

        return Challenge(
          id: id,
          title: c['title'] as String,
          description: c['description'] as String? ?? '',
          type: _parseType(c['type'] as String),
          status: challengeStatusOn(start, end, DateTime.now()),
          startDate: start,
          endDate: end,
          targetValue: target.toInt(),
          unit: c['unit'] as String? ?? 'units',
          myProgress: myProgress,
          participantCount: participants.length,
          isJoined: myEntry != null,
          coachName: '',
          emoji: c['emoji'] as String? ?? '🏆',
          leaderboard: _buildLeaderboard(participants, uid, target),
          rewards: [],
          badges: [],
        );
      }).toList();
    } catch (e) {
      reportError('LiveChallengeService.getActiveChallenges', e);
      rethrow;
    }
  }

  Future<void> joinChallenge(String challengeId) async {
    final uid = _db.auth.currentUser?.id;
    // P0-FL-53b · nothing was written, so this is not a join: returning here
    // read as success and the challenge was shown as joined.
    if (uid == null) throw StateError('not signed in');
    try {
      await _db.from('challenge_participants').insert({
        'challenge_id': challengeId,
        'user_id': uid,
        'current_progress': 0,
      });
    } on PostgrestException catch (e) {
      // Already joined (23505 unique_violation): a join, and no points again.
      // M18 · MC-3: read from the code, as live_community_service.dart does:
      // the text match also took any failure that merely mentioned
      // "duplicate" or "unique" as a join.
      if (e.code == '23505') return;
      rethrow;
    }
    if (_stillSignedIn(uid, 'joinChallenge')) {
      ScoreEngine().joinChallenge(challengeId); // +25
    }
  }

  Future<void> updateProgress(String challengeId, double progress) async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) return;
    await _db.from('challenge_participants').upsert({
      'challenge_id': challengeId,
      'user_id': uid,
      'current_progress': progress,
    }, onConflict: 'challenge_id,user_id');
    if (progress >= 1.0 && _stillSignedIn(uid, 'updateProgress')) {
      ScoreEngine().completeChallenge(challengeId); // +100, once
    }
  }

  /// P0-FL-57a · points go to whoever is signed in when they are awarded. If
  /// that is no longer [uid], who made the write, they are not awarded (they
  /// went to the next member) and the skipped award is recorded.
  bool _stillSignedIn(String uid, String write) {
    if (_db.auth.currentUser?.id == uid) return true;
    reportError('LiveChallengeService.$write.award',
        StateError('points not awarded: the signed-in member changed'));
    return false;
  }

  Future<void> createChallenge(Map<String, dynamic> data) async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) return;
    await _db.from('challenges').insert({
      ...data,
      'coach_id': uid,
      'status': 'active',
    });
  }

  ChallengeType _parseType(String t) => switch (t) {
    'steps' => ChallengeType.steps,
    'workout' => ChallengeType.workout,
    'nutrition' => ChallengeType.nutrition,
    _ => ChallengeType.workout,
  };

  List<LeaderboardEntry> _buildLeaderboard(
    List<Map<String, dynamic>> participants,
    String? myId,
    double target,
  ) {
    // M21 · F-01: each row's progress read once, tolerantly, before the sort.
    final read = [
      for (final p in participants)
        (p, _finiteOrNull(p['current_progress'],
                'challenge_participants.current_progress') ??
            0.0),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    return read.take(10).toList().asMap().entries.map((e) {
      final (p, progress) = e.value;
      return LeaderboardEntry(
        userId: p['user_id'] as String,
        userName: 'Participant',
        rank: e.key + 1,
        progress: target > 0 ? (progress / target).clamp(0, 1) : 0,
        score: progress.toInt(),
        isMe: p['user_id'] == myId,
      );
    }).toList();
  }
}
