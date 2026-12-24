import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/time/local_day.dart' show localWeekStart;
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/finite_number.dart';
import '../../auth/domain/auth_provider.dart';
import '../../checkins/domain/checkin_columns.dart';
/// Aggregated, real performance data for the Insights screen.
class InsightsData {
  final int todayScore;            // today's 12 Circle total (0-100)
  final double weekAvg;            // 7-day average total
  final double trendPct;           // % change today vs the week's average
  final List<int> last7;           // daily totals, oldest→newest
  final int workoutPts, nutritionPts, habitsPts, checkinPts, communityPts;
  final int workoutsThisWeek;
  final int? energy;               // latest check-in 1-5
  final double? sleepHours;
  final int? stress;               // 1-5
  final double? weightKg;
  final DateTime? lastCheckin;

  InsightsData({
    required this.todayScore,
    required this.weekAvg,
    required this.trendPct,
    required this.last7,
    required this.workoutPts,
    required this.nutritionPts,
    required this.habitsPts,
    required this.checkinPts,
    required this.communityPts,
    required this.workoutsThisWeek,
    this.energy,
    this.sleepHours,
    this.stress,
    this.weightKg,
    this.lastCheckin,
  });

  static InsightsData empty() => InsightsData(
        todayScore: 0, weekAvg: 0, trendPct: 0, last7: const [],
        workoutPts: 0, nutritionPts: 0, habitsPts: 0, checkinPts: 0,
        communityPts: 0, workoutsThisWeek: 0,
      );
}

/// Auto-disposed, so each visit to /insights reads again: kept for the
/// session, one failed read would be the answer until the app restarted.
final insightsProvider = FutureProvider.autoDispose<InsightsData>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  ref.watch(currentUserProvider);
  final db = Supabase.instance.client;
  final uid = db.auth.currentUser?.id;
  if (uid == null) return InsightsData.empty();

  final now = DateTime.now();
  // M18 · WEEK: both by the calendar; 24-hour steps back across a clock
  // change landed a day late (six days in "the last 7", a Tuesday week).
  final weekAgo = DateTime(now.year, now.month, now.day - 6);
  final weekStart = localWeekStart(now);
  final today = now.toIso8601String().split('T')[0];

  try {
    final scores = await db
        .from('daily_scores')
        .select()
        .eq('user_id', uid)
        .gte('score_date', weekAgo.toIso8601String().split('T')[0])
        // Oldest first, stated: postgrest-dart orders DESCENDING when
        // `ascending` is omitted. `last7` is drawn left to right.
        .order('score_date', ascending: true);
    final rows = List<Map<String, dynamic>>.from(scores);

    int t(Map<String, dynamic> r, String k) => (r[k] as num?)?.toInt() ?? 0;

    final totals = rows.map((r) => t(r, 'total_score')).toList();
    final weekAvg = totals.isEmpty ? 0.0 : totals.reduce((a, b) => a + b) / totals.length;
    final todayRow = rows.where((r) => r['score_date'] == today).toList();
    final todayScore = todayRow.isNotEmpty ? t(todayRow.first, 'total_score') : 0;
    final trend = weekAvg == 0 ? 0.0 : ((todayScore - weekAvg) / weekAvg) * 100;

    // Today's category breakdown — today's only. It fell back to the most
    // recent row, so on a day with no points yet "Today's Breakdown" showed an
    // earlier day's (Monday's "Workout 30/30" on a Thursday) beneath a ring
    // that, rightly, said today was 0.
    final ref0 = todayRow.isNotEmpty ? todayRow.first : const <String, dynamic>{};

    final checkin = await db
        .from('weekly_checkins')
        // Both families are selected: new rows carry the canonical 001 columns,
        // rows written before PD-B02 carry only the baseline pair. See
        // checkins/domain/checkin_columns.dart. M25 · C-3: `id`, so that a
        // value recorded as unreadable names its check-in (it read "null").
        .select('id, energy_level, energy, sleep_hours, sleep_hours_avg, stress_level, weight_kg, created_at')
        .eq('user_id', uid)
        .order('created_at', ascending: false)
        .limit(1)
        .maybeSingle();

    final workouts = await db
        .from('workout_logs')
        .select('id')
        .eq('user_id', uid)
        // The user's own Monday midnight, as the UTC instant it is: a zoneless
        // local string is read as UTC (the class #69 fixed in two siblings).
        .gte('completed_at',
            DateTime(weekStart.year, weekStart.month, weekStart.day).toUtc().toIso8601String());

    return InsightsData(
      todayScore: todayScore,
      weekAvg: weekAvg,
      trendPct: trend,
      last7: totals,
      workoutPts: t(ref0, 'workout_points'),
      nutritionPts: t(ref0, 'nutrition_points'),
      habitsPts: t(ref0, 'habits_points'),
      checkinPts: t(ref0, 'checkin_points'),
      communityPts: t(ref0, 'community_points'),
      workoutsThisWeek: (workouts as List).length,
      energy: checkin == null ? null : checkinEnergy(checkin)?.toInt(),
      sleepHours: checkin == null ? null : checkinSleepHours(checkin)?.toDouble(),
      stress: (checkin?['stress_level'] as num?)?.toInt(),
      // M24 · M23-NF-04: NaN/±Infinity (sent as strings) threw, and the
      // whole screen said "Could not load insights."; read as no weight.
      weightKg: finiteNumberOrNull(
          checkin?['weight_kg'], 'weekly_checkins.weight_kg ${checkin?['id']}'),
      lastCheckin: checkin?['created_at'] != null
          ? DateTime.tryParse(checkin!['created_at'] as String)
          : null,
    );
  } catch (e) {
    // Not `InsightsData.empty()`: that rendered as real numbers under "Real
    // numbers from your 12 Circle activity." — score 0, no workouts, no
    // history — and the screen's "Could not load insights." was unreachable.
    reportError('insightsProvider', e);
    rethrow;
  }
});
