import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/time/local_day.dart' show localWeekStart;
import '../../../core/utils/finite_number.dart';
import '../../../core/utils/read_all_rows.dart';
import '../../dashboard/domain/still_reading.dart' show accountLeft;

/// Per-client adherence snapshot for the coach Compliance Dashboard (Module 30).
/// Pure aggregation — reads existing data (daily_scores, workout_logs,
/// weekly_checkins, action_items, goals). No new tables, no writes.
class ComplianceSummary {
  final String clientId;
  final String name;
  final String? avatarUrl;

  /// Mean of `total_score` (0-100) across the last 7 days.
  final double avgScore;

  /// Workout sessions logged this week.
  final int workoutsThisWeek;

  /// Days since the most recent weekly check-in (null = never).
  final int? daysSinceCheckin;

  /// Action-item completion (0.0–1.0). null when none assigned.
  final double? actionCompletion;

  /// Active goals currently on pace toward target.
  final int goalsOnTrack;
  final int goalsTotal;

  ComplianceSummary({
    required this.clientId,
    required this.name,
    this.avatarUrl,
    required this.avgScore,
    required this.workoutsThisWeek,
    required this.daysSinceCheckin,
    required this.actionCompletion,
    required this.goalsOnTrack,
    required this.goalsTotal,
  });

  /// Composite 0–100 adherence score, weighted across the signals we have.
  /// Each sub-signal degrades gracefully when there's no data for it.
  double get compliance {
    // Daily score: already 0-100.
    final scorePart = avgScore.clamp(0, 100);
    // Workouts: target ~4/week.
    final workoutPart = ((workoutsThisWeek / 4) * 100).clamp(0, 100).toDouble();
    // Check-in recency: full credit within 7 days, zero by 21+.
    final double checkinPart;
    if (daysSinceCheckin == null) {
      checkinPart = 0;
    } else if (daysSinceCheckin! <= 7) {
      checkinPart = 100;
    } else if (daysSinceCheckin! >= 21) {
      checkinPart = 0;
    } else {
      checkinPart = (100 - ((daysSinceCheckin! - 7) / 14) * 100);
    }
    // Action items: completion rate, neutral (skipped) when none assigned.
    final actionPart = actionCompletion == null ? null : actionCompletion! * 100;

    final parts = <double>[
      scorePart.toDouble(),
      workoutPart,
      checkinPart,
      if (actionPart != null) actionPart,
    ];
    final sum = parts.fold<double>(0, (a, b) => a + b);
    return sum / parts.length;
  }

  /// on-track ≥ 75, at-risk 50–74, off-track < 50.
  String get status {
    final c = compliance;
    if (c >= 75) return 'on_track';
    if (c >= 50) return 'at_risk';
    return 'off_track';
  }
}

class ComplianceService {
  final _db = Supabase.instance.client;

  /// Build the compliance roster for the signed-in coach's active clients.
  Future<List<ComplianceSummary>> getRoster() async {
    final coachId = _db.auth.currentUser?.id;
    if (coachId == null) return [];

    // M24 · M22-C08-F6: the coach this read started for has left: nothing
    // more is asked as them. Paging (M22 · C-08) made one roster up to
    // dozens of requests, and after a sign-out or another coach's sign-in
    // the rest went out under the next token with this coach's client ids
    // (the provider threw the answer away afterwards). Asked between reads
    // and before every later page, as the triage does (`_stillMine`).
    void stillMine() {
      if (accountLeft(coachId)) {
        throw StateError('compliance roster: the signed-in account changed');
      }
    }

    // 1. Active clients of this coach.
    final rels = await _db
        .from('coach_client_relationships')
        .select('client_id')
        .eq('coach_id', coachId)
        .eq('status', 'active');
    final clientIds =
        (rels as List).map((r) => r['client_id'] as String).toList();
    stillMine();
    if (clientIds.isEmpty) return [];

    // 2. Profiles.
    final profiles = await _db
        .from('user_profiles')
        .select('id, first_name, last_name, avatar_url')
        .inFilter('id', clientIds);
    stillMine();
    final profileMap = {
      for (final p in profiles as List) p['id'] as String: p,
    };

    final now = DateTime.now();
    // M18 · WEEK: both by the calendar; 24-hour steps back across a clock
    // change landed a day late (six days in "the last 7", a Tuesday week).
    final weekAgo = DateTime(now.year, now.month, now.day - 6);
    final weekStart = localWeekStart(now);

    // 3. Batched aggregate sources (one read each, filtered to the cohort).
    // M22 · C-08: each read is paged. One request is answered with at most
    // `max_rows` (1000) rows and nothing says the rest exist, so across a
    // whole roster the clients past the cut lost their check-in credit and
    // their action items, and the coach saw them as less compliant than they
    // were. Every paged read orders by `id` last so no row is read twice.
    final scores = await readAllRows(() => _db
        .from('daily_scores')
        .select('id, user_id, total_score, score_date')
        .inFilter('user_id', clientIds)
        .gte('score_date', weekAgo.toIso8601String().split('T')[0])
        .order('id', ascending: true), beforeNextPage: stillMine);
    stillMine();

    // `workout_sessions`, not `workout_logs`: the latter has no coach-read
    // policy (003:193, owner-only) and an RLS-filtered SELECT returns 200 + [],
    // so every client's adherence read as zero completed workouts. The former
    // is coach-readable by 100_rls_harden_client_data.sql. `status` is filtered
    // because an abandoned session is not an adherence event.
    final workouts = await readAllRows(() => _db
        .from('workout_sessions')
        .select('id, user_id, completed_at')
        .inFilter('user_id', clientIds)
        .eq('status', 'completed')
        // The coach's Monday midnight as a UTC instant: zoneless is read as UTC,
        // which began the week at Monday 00:00 UTC (the class #69 fixed).
        .gte('completed_at',
            DateTime(weekStart.year, weekStart.month, weekStart.day)
                .toUtc()
                .toIso8601String())
        .order('id', ascending: true), beforeNextPage: stillMine);
    stillMine();

    // Only each client's newest check-in is used: paged newest first until
    // every client has been seen.
    final lastCheckin = await readFirstPerKey(
      () => _db
          .from('weekly_checkins')
          .select('id, user_id, created_at')
          .inFilter('user_id', clientIds)
          .order('created_at', ascending: false)
          .order('id', ascending: true),
      keyOf: (c) => c['user_id'] as String?,
      wanted: clientIds.toSet(),
      beforeNextPage: stillMine,
    );
    stillMine();

    final actions = await readAllRows(() => _db
        .from('action_items')
        .select('id, client_id, status')
        .inFilter('client_id', clientIds)
        .order('id', ascending: true), beforeNextPage: stillMine);
    stillMine();

    final goals = await readAllRows(() => _db
        .from('goals')
        .select(
            'id, client_id, status, type, start_value, current_value, target_value')
        .inFilter('client_id', clientIds)
        .eq('status', 'active')
        .order('id', ascending: true), beforeNextPage: stillMine);
    stillMine();

    // 4. Fold per client.
    final summaries = <ComplianceSummary>[];
    for (final cid in clientIds) {
      final p = profileMap[cid] as Map<String, dynamic>?;
      final name = p == null
          ? 'Client'
          : '${p['first_name'] ?? ''} ${p['last_name'] ?? ''}'.trim();

      // avg score
      final myScores = scores
          .where((s) => s['user_id'] == cid)
          .map((s) => (s['total_score'] as num?)?.toDouble() ?? 0)
          .toList();
      final avg = myScores.isEmpty
          ? 0.0
          : myScores.reduce((a, b) => a + b) / myScores.length;

      // workouts this week
      final wkts = workouts.where((w) => w['user_id'] == cid).length;

      // last check-in
      final myCheckin = lastCheckin[cid];
      int? daysSince;
      if (myCheckin != null) {
        final last = DateTime.tryParse(myCheckin['created_at'] as String);
        if (last != null) daysSince = now.difference(last).inDays;
      }

      // action completion
      final myActions = actions.where((a) => a['client_id'] == cid).toList();
      double? actionRate;
      if (myActions.isNotEmpty) {
        final done =
            myActions.where((a) => a['status'] == 'completed').length;
        actionRate = done / myActions.length;
      }

      // goals on track
      final myGoals = goals.where((g) => g['client_id'] == cid).toList();
      int onTrack = 0;
      for (final g in myGoals) {
        if (_goalOnTrack(g)) onTrack++;
      }

      summaries.add(ComplianceSummary(
        clientId: cid,
        name: name.isEmpty ? 'Client' : name,
        avatarUrl: p?['avatar_url'] as String?,
        avgScore: avg,
        workoutsThisWeek: wkts,
        daysSinceCheckin: daysSince,
        actionCompletion: actionRate,
        goalsOnTrack: onTrack,
        goalsTotal: myGoals.length,
      ));
    }

    // Worst adherence first — that's who the coach acts on.
    summaries.sort((a, b) => a.compliance.compareTo(b.compliance));
    return summaries;
  }

  /// A goal is "on track" once it's at least 50% of the way to target —
  /// a lightweight heuristic (no per-goal timeline data required).
  ///
  /// M22 · X-01: a value that is not a finite number (NaN/±Infinity, sent as
  /// strings) is read as no value and reported. It threw, and one client's
  /// goal failed the whole roster. The goal is still counted in the total; it
  /// is never "on track". The report names the goal row, not the client
  /// (app_failure.dart: no personal data in what is reported).
  bool _goalOnTrack(Map<String, dynamic> g) {
    final id = '${g['id']}';
    final start = finiteNumberOrNull(g['start_value'], 'goals.start_value $id');
    final current =
        finiteNumberOrNull(g['current_value'], 'goals.current_value $id');
    final target =
        finiteNumberOrNull(g['target_value'], 'goals.target_value $id');
    if (start == null || current == null || target == null) return false;
    final span = target - start;
    if (span == 0) return current == target;
    final progress = (current - start) / span; // works for up or down goals
    return progress >= 0.5;
  }
}
