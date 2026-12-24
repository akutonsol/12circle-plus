import 'package:supabase_flutter/supabase_flutter.dart';
import 'models/checkin_model.dart';
import '../../notifications/data/notification_service.dart';
import '../../coach/data/score_service.dart';
import '../../scoring/data/score_engine.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/finite_number.dart';
import '../domain/checkin_columns.dart';
import '../domain/checkin_hub.dart';
import '../domain/nutrition_compliance.dart';
import '../domain/checkin_known.dart';

/// Whether the screen a save was started on still holds it. A typedef, not an
/// inline function type: ERR-G1 reads a parameter list up to the first `)`.
typedef StillHolds = bool Function();

/// DD-B3 (2026-12-02): told, once a weekly check-in is saved, whether THAT write
/// named a coach -- the only case in which `trg_notify_coach_on_checkin` (migration
/// 004) tells one. A resubmission, several active coaches, a failed coach lookup or
/// no coach names none, and the screen must not say a coach was notified then.
/// A typedef, and no brackets in the parameter list: the query-failure guard
/// (ERR-G1) reads a declaration's parameters up to the first closing bracket.
typedef CheckinSaved = void Function(bool coachNotified);

/// The check-in week [date] falls in: its Monday, and that Monday's ISO-8601
/// week number.
///
/// J9: the number used to be counted from [date] in [date]'s own calendar
/// year, so one week that crosses 1 January (Monday 2026-12-28 .. Sunday
/// 2027-01-03) was "Week 53" on its first days and "Week 1" on its last, for
/// the same row (rows are keyed by `week_start_date`). Counting from the
/// Monday gives one number per week. Every week of 2026 keeps the number it
/// had (2026 began on a Thursday, where the two counts agree).
({int weekNumber, DateTime weekStart}) checkinWeekInfo(DateTime date) {
  final day = DateTime(date.year, date.month, date.day);
  final monday = DateTime(day.year, day.month, day.day - (day.weekday - 1));
  // ISO-8601: the week belongs to the year of its Thursday; week 1 is the
  // week holding that year's first Thursday. Calendar arithmetic only, so a
  // daylight-saving change cannot shift the count.
  final thursday = DateTime(monday.year, monday.month, monday.day + 3);
  final jan1 = DateTime(thursday.year, 1, 1);
  final dayOfYear = DateTime.utc(thursday.year, thursday.month, thursday.day)
          .difference(DateTime.utc(jan1.year, 1, 1))
          .inDays;
  return (weekNumber: dayOfYear ~/ 7 + 1, weekStart: monday);
}

class WeeklyCheckinService {
  final _supabase = Supabase.instance.client;

  ({int weekNumber, DateTime weekStart}) _weekInfo(DateTime date) =>
      checkinWeekInfo(date);

  /// The client's weekly check-in history.
  ///
  /// **F-15/F-16: the error propagates.** This ended `catch (e) { return []; }`,
  /// so a failed read arrived as an empty list and FIT-023's history section
  /// would have said the client had never checked in. Signed out is still an
  /// empty list — that is a real answer, not a failure.
  Future<List<WeeklyCheckin>> getWeeklyCheckins({int limit = 10}) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return [];
    final data = await _supabase
        .from('weekly_checkins')
        .select()
        .eq('user_id', userId)
        .order('week_start_date', ascending: false)
        .limit(limit);
    return (data as List)
        .map((row) => _fromRow(row as Map<String, dynamic>, userId))
        .toList();
  }

  Future<WeeklyCheckin> getCurrentWeekCheckin() async {
    final userId = _supabase.auth.currentUser?.id;
    final now = DateTime.now();
    final info = _weekInfo(now);

    if (userId != null) {
      try {
        final data = await _supabase
            .from('weekly_checkins')
            .select()
            .eq('user_id', userId)
            .eq('week_start_date', info.weekStart.toIso8601String().split('T')[0])
            .maybeSingle();
        if (data != null) return _fromRow(data, userId);
      } catch (e, st) {
        // Not a `pending` week: that is the answer "you have not checked in".
        reportError('WeeklyCheckinService.getCurrentWeekCheckin', e, st);
        rethrow;
      }
    }

    return WeeklyCheckin(
      id: 'pending-${info.weekStart.toIso8601String()}',
      weekNumber: info.weekNumber,
      weekStartDate: info.weekStart,
      status: CheckinStatus.pending,
      responses: const [],
      overallScore: 0,
    );
  }

  /// Whether this week already has a submitted check-in — **honestly**.
  ///
  /// CON-01 (live). `getCurrentWeekCheckin()` above used to swallow a failure
  /// and return a `pending` row, so a failed read was indistinguishable from
  /// "you have not checked in this week". The screen branches on exactly that
  /// and opens the form, which is how a duplicate gets written — the same
  /// defect the daily path had.
  ///
  /// `upsert(onConflict: 'user_id,week_start_date')` means a duplicate submit
  /// overwrites rather than doubling the row, so this is not data corruption.
  /// It is still the user being told something untrue about their own week.
  ///
  /// A failure is recorded, answers [CheckinKnown.unknown], and is left in
  /// [weekStatusError] for the screen's next step.
  Future<CheckinKnown> weekStatus() async {
    weekStatusError = null;
    final userId = _supabase.auth.currentUser?.id;
    // Signed out is an answer, not a failure.
    if (userId == null) return CheckinKnown.notDone;
    final info = _weekInfo(DateTime.now());
    try {
      final data = await _supabase
          .from('weekly_checkins')
          .select('status')
          .eq('user_id', userId)
          .eq('week_start_date', info.weekStart.toIso8601String().split('T')[0])
          .maybeSingle();
      if (data == null) return CheckinKnown.notDone;
      // PD8: a week the coach has reviewed is done too, and is not reopened.
      return const {'submitted', 'reviewed'}.contains(data['status'])
          ? CheckinKnown.done
          : CheckinKnown.notDone;
    } catch (e, st) {
      reportError('WeeklyCheckinService.weekStatus', e, st);
      weekStatusError = e;
      return CheckinKnown.unknown;
    }
  }

  /// Why the last [weekStatus] answered `unknown`, or null when it did not.
  Object? weekStatusError;

  /// Nutrition adherence for the check-in week, or null when it cannot be told.
  /// A failure here must never block the check-in itself, so it is reported and
  /// swallowed into null — the readers already render null honestly.
  Future<int?> _derivedCompliance(String userId, DateTime weekStart, DateTime now) async {
    try {
      final plan = await _supabase
          .from('client_nutrition_plans')
          .select('calories_target')
          .eq('client_id', userId)
          .eq('is_active', true)
          .maybeSingle();
      final target = (plan?['calories_target'] as num?);
      if (target == null) return null;
      if (!_stillSignedIn(userId)) return null; // the caller refuses the save
      final weekEnd = DateTime(weekStart.year, weekStart.month, weekStart.day + 7);
      final rows = await _supabase
          .from('nutrition_logs')
          .select('calories, logged_at')
          .eq('user_id', userId)
          .gte('logged_at', weekStart.toUtc().toIso8601String())
          .lt('logged_at', weekEnd.toUtc().toIso8601String());
      final logs = [
        for (final r in (rows as List))
          if (DateTime.tryParse('${r['logged_at']}') != null)
            (
              at: DateTime.parse('${r['logged_at']}').toLocal(),
              calories: (r['calories'] as num?) ?? 0,
            ),
      ];
      return nutritionCompliancePercent(
          logs: logs, target: target, weekStart: weekStart, now: now);
    } catch (e) {
      reportError('WeeklyCheckinService._derivedCompliance', e);
      return null;
    }
  }

  /// P0-FL-59c · whether [userId] is still the signed-in account; asked before
  /// every step that follows an await, because the step would run as whoever
  /// is signed in by then.
  bool _stillSignedIn(String userId) => _supabase.auth.currentUser?.id == userId;

  /// [expectedUid] is the member the answers belong to (the one the form was
  /// filled in by). With another account signed in nothing is written: the
  /// upsert would replace THAT member's week. Without it, the member is whoever
  /// is signed in when this is called.
  ///
  /// [stillHolds] is asked with it, before every read and before the write: a
  /// form that has been dropped (its member left) does not save even if the same
  /// member is back by then. Each read answers for whoever is signed in when it
  /// is sent, so one sent as somebody else would say there is no reviewed week.
  Future<bool> submitWeeklyCheckin({
    required int mood,
    required int energy,
    required int stress,
    required double sleepHoursAvg,
    String? notes,
    String? expectedUid,
    StillHolds? stillHolds,
    CheckinSaved? onSaved, // DD-B3: see CheckinSaved
  }) async {
    final userId = expectedUid ?? _supabase.auth.currentUser?.id;
    if (userId == null) return false;
    bool holds() => _stillSignedIn(userId) && (stillHolds?.call() ?? true);
    if (!holds()) return _refuseSubmit();

    final now = DateTime.now();
    final info = _weekInfo(now);
    final score = _computeScore(
      mood: mood, energy: energy, stress: stress, sleepHoursAvg: sleepHoursAvg);
    final compliance = await _derivedCompliance(userId, info.weekStart, now);
    final weekStart = info.weekStart.toIso8601String().split('T')[0];
    if (!holds()) return _refuseSubmit();
    final (:reviewed, :coachId) = await _weekBeforeWrite(userId, weekStart, holds);
    // Before the PD8 check too: the account that arrived meanwhile is not told
    // about this member's week.
    if (!holds()) return _refuseSubmit();
    // PD8: a reviewed week cannot be resubmitted. The form can still be open
    // from before the review landed; writing it would overwrite the answers the
    // coach replied to and put the week back in the queue as `submitted`.
    if (reviewed) throw StateError(alreadyReviewedMessage);

    try {
      await _supabase.from('weekly_checkins').upsert({
        'user_id': userId,
        'week_number': info.weekNumber,
        'week_start_date': weekStart,
        'status': 'submitted',
        'mood': mood,
        // PD-B02: the 001 family is canonical. These were 'energy' and
        // 'sleep_hours_avg' — real columns, but not the ones ai-coach,
        // insights_provider or the coach review queue read, so a saved check-in
        // reached the AI as "Energy: undefined/5". See checkin_columns.dart.
        'energy_level': energy,
        'stress_level': stress,
        'sleep_hours': sleepHoursAvg,
        'notes': notes ?? '',
        'overall_score': score,
        // Derived, never asked (see nutrition_compliance.dart). Omitted when it
        // cannot be computed, so a re-submit never overwrites a stored value with NULL.
        if (compliance != null) 'compliance_percent': compliance,
        // Coach notification (CHK-001) is handled server-side by the
        // trg_notify_coach_on_checkin DB trigger, which needs coach_id on the
        // INSERT. Sent only on the first submission: see _weekBeforeWrite.
        if (coachId != null) 'coach_id': coachId,
        // UTC, stated: timestamptz reads a zoneless time as UTC.
        'submitted_at': now.toUtc().toIso8601String(),
      }, onConflict: 'user_id,week_start_date');
    } catch (e) {
      // Rule O: this was a silent `return false`. The retired CheckinService
      // reported its save failure through the sink; that obligation moves to the
      // writer that is actually live, instead of vanishing with the old file.
      reportError('WeeklyCheckinService.submitWeeklyCheckin', e);
      return false;
    }
    onSaved?.call(coachId != null);
    // Award 12 Circle Score check-in points (SCR-004) — idempotent. After the
    // save, and outside its try: the check-in is written whether or not these
    // land, and reporting it as unsaved invited a resubmission of a saved row.
    // Both award whoever is signed in, so each asks first (P0-FL-59c).
    try {
      if (!_stillSignedIn(userId)) {
        throw StateError('points not awarded: the signed-in account changed');
      }
      await ScoreService().addCheckinPoints();
    } catch (e) {
      reportError('WeeklyCheckinService.submitWeeklyCheckin.dailyPoints', e);
    }
    try {
      if (!_stillSignedIn(userId)) {
        throw StateError('points not awarded: the signed-in account changed');
      }
      await ScoreEngine().weeklyCheckin(weekStart);
    } catch (e) {
      reportError('WeeklyCheckinService.submitWeeklyCheckin.weeklyPoints', e);
    }
    return true;
  }

  bool _refuseSubmit() {
    reportError('WeeklyCheckinService.submitWeeklyCheckin',
        StateError('check-in not saved: the signed-in account changed'));
    return false;
  }

  /// What the save needs to know about this week's existing row, read once:
  /// whether the coach has reviewed it (PD8 — then nothing is written), and the
  /// coach to name on it, or null.
  ///
  /// The coach is named only on the week's first row: the notify trigger fires
  /// on INSERT, and the authorship trigger (114) refuses a client CHANGING
  /// coach_id on UPDATE, so a resubmission that sent it would fail the whole
  /// save. Only when the client has exactly one active coach: with several there
  /// is no single right one, and naming either would notify a coach at random.
  /// A failed lookup answers (reviewed: false, coachId: null), which leaves the
  /// save as it was before this existed, so it never blocks the check-in.
  Future<({bool reviewed, String? coachId})> _weekBeforeWrite(
      String userId, String weekStart, StillHolds holds) async {
    try {
      final existing = await _supabase
          .from('weekly_checkins')
          .select('id, status')
          .eq('user_id', userId)
          .eq('week_start_date', weekStart)
          .maybeSingle();
      if (existing != null) {
        return (reviewed: existing['status'] == 'reviewed', coachId: null);
      }
      if (!holds()) return (reviewed: false, coachId: null); // the caller refuses
      final rows = await _supabase
          .from('coach_client_relationships')
          .select('coach_id')
          .eq('client_id', userId)
          .eq('status', 'active')
          .limit(2);
      final coaches = List<Map<String, dynamic>>.from(rows as List);
      return (
        reviewed: false,
        coachId: coaches.length == 1 ? coaches.single['coach_id'] as String? : null,
      );
    } catch (e) {
      reportError('WeeklyCheckinService._weekBeforeWrite', e);
      return (reviewed: false, coachId: null);
    }
  }

  /// What the client is told when [submitWeeklyCheckin] refuses a reviewed week.
  static const alreadyReviewedMessage =
      "Your coach has already reviewed this week's check-in — nothing was changed.";

  /// Whether a check-in tells the coach to look at this client. Pure; moved here
  /// unchanged from the retired CheckinService.
  /// DD-B3, pre-submit half (security closure run, 2026-12-02): whether
  /// submitting this week's check-in NOW would name, and so notify, a coach --
  /// the same rule the save applies (_weekBeforeWrite: the week's first row,
  /// exactly one active coach). The form showed "Your coach will be notified"
  /// whenever stress was high, including when no coach would be told. A failed
  /// lookup answers false (reported as _weekBeforeWrite): the screen then
  /// claims nothing. [expectedUid] is the member the form belongs to.
  Future<bool> wouldNotifyCoach({String? expectedUid}) async {
    final userId = expectedUid ?? _supabase.auth.currentUser?.id;
    if (userId == null || !_stillSignedIn(userId)) return false;
    final weekStart = _weekInfo(DateTime.now()).weekStart.toIso8601String().split('T')[0];
    // A failed lookup is reported by _weekBeforeWrite under its own name (a
    // literal: the ec23 negative control anchors on literal reportError calls).
    final (:reviewed, :coachId) =
        await _weekBeforeWrite(userId, weekStart, () => _stillSignedIn(userId));
    return !reviewed && coachId != null;
  }

  static bool needsCoachAttention({required int energy, required int stress}) {
    return energy <= 2 || stress >= 4;
  }

  /// Consecutive submitted WEEKS — see [weeklyStreak]. `null` when the read
  /// failed, never `0`: a failed read reported as 0 is a number the screen cannot
  /// support (F-15). Signed out is a real answer, so it is 0.
  Future<int?> getCheckinStreak() async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return 0;
    try {
      // M25 · W6 · PS-I4-09: newest first, a page of 60 weeks at a time, until
      // the run has ended inside what was read (as progress_screen's
      // _readPhotoStreak): it was counted over the newest 60 only.
      const page = 60;
      final now = DateTime.now();
      final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
      final weeks = <DateTime>[];
      (DateTime, DateTime)? ends; // the last page's first and last week
      for (var from = 0;; from += page) {
        // The next page is A's weeks asked for on whoever is signed in now.
        if (from > 0 && !_stillSignedIn(userId)) {
          throw StateError('getCheckinStreak: the signed-in account changed');
        }
        final data = await _supabase
            .from('weekly_checkins')
            .select('week_start_date')
            .eq('user_id', userId)
            // A week the coach has replied to was still checked in: replying
            // moves it to `reviewed`, and that took it out of the streak.
            .inFilter('status', const ['submitted', 'reviewed'])
            .order('week_start_date', ascending: false)
            .range(from, from + page - 1);
        final got = [
          for (final r in data as List) DateTime.parse(r['week_start_date'] as String)
        ];
        // One row per week (weekly_checkins_user_week_unique): a page that
        // begins and ends with the last page's weeks is that page again (a
        // server not honouring the range), which would be asked for without
        // end. W6b (REVIEW_W6 F4), readAllRows-style but not its exact rule
        // (TIDY2, REVIEW_W6b N1): readAllRows compares the `id`s of full
        // pages only; this compares the same (first, last) weeks of every
        // page with rows. A week checked in ahead of the read between two
        // pages only shifts the next one by a week, and that read is correct
        // (weeklyStreak counts the repeated week once).
        if (got.isNotEmpty) {
          if ((got.first, got.last) == ends) {
            throw StateError('paged read did not advance: the page at offset '
                '$from repeats the one before it');
          }
          ends = (got.first, got.last);
        }
        weeks.addAll(got);
        final streak = weeklyStreak(weeks, now);
        if (got.length < page || streak == 0) return streak;
        // The run is over once a week before its first week has been read.
        if (got.last.isBefore(
            DateTime(monday.year, monday.month, monday.day - 7 * streak))) {
          return streak;
        }
      }
    } catch (e) {
      reportError('WeeklyCheckinService.getCheckinStreak', e);
      return null;
    }
  }

  double _computeScore({
    required int mood,
    required int energy,
    required int stress,
    required double sleepHoursAvg,
  }) {
    final moodScore = (mood / 5) * 10;
    final energyScore = (energy / 5) * 10;
    final stressScore = ((6 - stress) / 5) * 10;
    final sleepScore = (sleepHoursAvg.clamp(0, 9) / 9) * 10;
    final avg = (moodScore + energyScore + stressScore + sleepScore) / 4;
    return double.parse(avg.toStringAsFixed(1));
  }

  /// Coach-side: fetch all clients' submitted weekly checkins awaiting review,
  /// joined with basic client profile info.
  Future<List<Map<String, dynamic>>> getSubmittedCheckinsForCoach() async {
    final coachId = _supabase.auth.currentUser?.id;
    try {
      final data = await _supabase
          .from('weekly_checkins')
          .select('*, user_profiles!weekly_checkins_user_id_fkey(first_name, last_name, email)')
          .eq('status', 'submitted')
          .order('submitted_at', ascending: true);
      return List<Map<String, dynamic>>.from(data);
    } catch (e) {
      // Asked as another account by now: its rows are not this coach's queue.
      if (_supabase.auth.currentUser?.id != coachId) rethrow;
      // Fallback if the FK relationship name differs: fetch without join
      try {
        final data = await _supabase
            .from('weekly_checkins')
            .select()
            .eq('status', 'submitted')
            .order('submitted_at', ascending: true);
        return List<Map<String, dynamic>>.from(data);
      } catch (e2) {
        // Not `[]`: a queue that could not be read is not a queue with nothing
        // in it, and the review screen states the difference (EC-G8).
        rethrow;
      }
    }
  }

  Future<bool> submitCoachFeedback({
    required String checkinId,
    required String message,
    required List<String> recommendations,
    required String coachName,
  }) async {
    final coachId = _supabase.auth.currentUser?.id;
    try {
      final updated = await _supabase.from('weekly_checkins').update({
        'status': 'reviewed',
        'feedback_message': message,
        'feedback_recommendations': recommendations,
        'coach_name': coachName,
        'reviewed_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', checkinId).select('user_id').maybeSingle();
      // A 0-row update is not a success (QAX-ERR-02): RLS filters the row out
      // when the coaching relationship is no longer active, and no error is
      // raised. Reporting "Feedback submitted!" then loses the review.
      if (updated == null) return false;
      // Notify the client that their coach responded (CHK-003).
      final clientId = updated['user_id'] as String?;
      if (clientId != null && _supabase.auth.currentUser?.id != coachId) {
        // Saved as the coach who wrote it. The notification would go out as the
        // account that arrived meanwhile (P0-FL-59c).
        reportError('WeeklyCheckinService.submitCoachFeedback.notify',
            StateError('client not notified: the signed-in account changed'));
      } else if (clientId != null) {
        await NotificationService().notifyUser(
          recipientId: clientId,
          type: 'checkin',
          title: 'Coach Feedback Ready',
          body: '$coachName reviewed your check-in and left feedback.',
        );
      }
      return true;
    } catch (e, st) {
      reportError('WeeklyCheckinService.submitCoachFeedback', e, st);
      return false;
    }
  }

  /// [memberId] is who the read asked for, where the row does not say.
  WeeklyCheckin _fromRow(Map<String, dynamic> row, String memberId) {
    final statusStr = row['status'] as String? ?? 'pending';
    final status = CheckinStatus.values.firstWhere(
      (s) => s.name == statusStr,
      orElse: () => CheckinStatus.pending,
    );

    CoachFeedback? feedback;
    if (status == CheckinStatus.reviewed && row['feedback_message'] != null) {
      feedback = CoachFeedback(
        message: row['feedback_message'] as String,
        recommendations: (row['feedback_recommendations'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            [],
        reviewedAt: row['reviewed_at'] != null
            ? DateTime.parse(row['reviewed_at'])
            : DateTime.now(),
        coachName: row['coach_name'] as String? ?? 'Coach',
      );
    }

    final responses = <CheckinResponse>[];
    if (row['mood'] != null) {
      responses.add(CheckinResponse(questionId: 'mood', answer: row['mood']));
    }
    // questionId stays 'energy' / 'sleep_hours_avg': the history screen and
    // checkin_detail_test key on them. Only the SOURCE column follows the ruling.
    final energyValue = checkinEnergy(row);
    if (energyValue != null) {
      responses.add(CheckinResponse(questionId: 'energy', answer: energyValue));
    }
    if (row['stress_level'] != null) {
      responses.add(CheckinResponse(questionId: 'stress_level', answer: row['stress_level']));
    }
    final sleepValue = checkinSleepHours(row);
    if (sleepValue != null) {
      responses.add(CheckinResponse(questionId: 'sleep_hours_avg', answer: sleepValue));
    }
    if (row['notes'] != null && (row['notes'] as String).isNotEmpty) {
      responses.add(CheckinResponse(questionId: 'notes', answer: row['notes']));
    }

    return MemberCheckin(
      memberId: row['user_id'] as String? ?? memberId,
      id: row['id'] as String,
      weekNumber: row['week_number'] as int,
      weekStartDate: DateTime.parse(row['week_start_date']),
      status: status,
      responses: responses,
      feedback: feedback,
      // M25 · W6 · NUM-X3-R1: unreadable ('NaN', ±Infinity) is no score,
      // recorded (as the coach's review screen, M24 · NUM-02). Cast, one such
      // week failed the member's whole history.
      overallScore: finiteNumberOrNull(row['overall_score'],
              'weekly_checkins.overall_score ${row['id']}') ??
          0,
      submittedAt: row['submitted_at'] != null
          ? DateTime.parse(row['submitted_at'])
          : null,
    );
  }
}
