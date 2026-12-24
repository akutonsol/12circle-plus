import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/read_all_rows.dart';

/// A habit's streak: the run of consecutive local calendar days in [dates]
/// (`yyyy-mm-dd`, `habit_logs.logged_date`) ending today, or yesterday when
/// today is not done yet.
///
/// M18 · STREAK: it walked back from now in 24-hour steps; across a clock
/// change that skips a day (a 3-day streak read 2) or counts one twice (read
/// 4). It steps by calendar day.
@visibleForTesting
int habitStreakFrom(Set<String> dates, DateTime now) {
  String fmt(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  var day = DateTime(now.year, now.month, now.day);
  // If today not completed yet, start from yesterday
  if (!dates.contains(fmt(day))) day = DateTime(day.year, day.month, day.day - 1);
  var streak = 0;
  while (dates.contains(fmt(day))) {
    streak++;
    day = DateTime(day.year, day.month, day.day - 1);
  }
  return streak;
}

class CoachProgramService {
  final _db = Supabase.instance.client;

  /// M24 · M23-NF-02/NF-10: why the last [createEngineProgram] or
  /// [submitWeeklyFeedback] failed (already recorded), for the next step said
  /// to the coach (the connection only when it IS the connection), as
  /// `CustomExerciseService.lastError`.
  Object? lastError;

  // ── Program Intelligence (Dynamic Program Builder) ───────
  /// Deterministic plan for a strategy: mesocycles + per-week targets. Null if 093 absent.
  Future<Map<String, dynamic>?> planProgram(Map<String, dynamic> strategy) async {
    try {
      final res = await _db.rpc('plan_program', params: {'p_strategy': strategy});
      if (res is Map) return res.cast<String, dynamic>();
      // Mission 18 (WK-F7): an answer that is not a plan (a missing or older
      // RPC) is a failure too: it was returned as null with no trace.
      reportError('CoachProgramService.planProgram',
          StateError('plan_program answered ${res.runtimeType}, not a plan'));
      return null;
    } catch (e, st) {
      // Mission 17 (WK-3): reported, not swallowed. The screen says it failed.
      reportError('CoachProgramService.planProgram', e, st);
      return null;
    }
  }

  /// Create an engine-generated program from a plan, snapshot v1, return its id.
  Future<String?> createEngineProgram(
      Map<String, dynamic> strategy, Map<String, dynamic> plan, {String? name}) async {
    lastError = null; // never report an earlier call's error
    final coachId = _db.auth.currentUser?.id; // whom createProgram stamps
    try {
      // Mission 15 (workout engine, round 2): the length the coach chose is
      // stored. With no `duration_weeks` the column default (12) was saved for
      // a 4-, 16- or 24-week plan: Programs read "12 wks", the Week picker
      // stopped at 12 and the client page said "Program complete" in week 13,
      // while the engine RPCs read the plan's own length — so that one wins.
      // The first whole number of the two, used for the name as well, so the
      // name never says 16wk over an 8-week program (batch-3 review).
      final weeks = [plan['duration_weeks'], strategy['duration_weeks']]
          .whereType<int>()
          .firstOrNull;
      final prog = await createProgram({
        'name': name ?? '${strategy['program_type'] ?? 'Program'} · ${weeks ?? 12}wk',
        'description': 'Engine-generated (${strategy['progression_model'] ?? 'linear'}).',
        'strategy': strategy, 'plan': plan, 'engine_generated': true,
        if (weeks is int) 'duration_weeks': weeks,
      });
      final id = prog['id'] as String;
      // M25 · X-7 · P0-FL-59d: the insert is a wait in which someone else can
      // sign in (or nobody). The snapshot is asked for by the coach who saved
      // the programme, or not at all, as assignProgram's notice; the
      // programme is saved, so it is returned.
      if (_db.auth.currentUser?.id != coachId) {
        reportError('CoachProgramService.snapshotProgramVersion',
            StateError('snapshot not taken: the signed-in account changed'));
        return id;
      }
      // Mission 17 (WK-2): the programme is saved by now. A failed v1 snapshot
      // was swallowed with the insert's failures into "Save failed", and a
      // retry saved the programme a second time. It is reported; the saved
      // programme is returned.
      try {
        await _db.rpc('snapshot_program_version', params: {'p_program_id': id, 'p_reason': 'initial'});
      } catch (e, st) {
        reportError('CoachProgramService.snapshotProgramVersion', e, st);
      }
      return id;
    } catch (e, st) {
      lastError = e;
      reportError('CoachProgramService.createEngineProgram', e, st);
      return null;
    }
  }

  /// Materialize one week's workouts by reusing build_workout per session.
  ///
  /// **Errors propagate.** This used to swallow every failure into `null`, and
  /// the engine's own failure mode was worse than silent: an empty selection
  /// was written as a workout with no exercises and reported as a successful
  /// materialization. Migration 119 makes an empty selection raise; swallowing
  /// that here would put the silence straight back.
  Future<Map<String, dynamic>?> materializeWeek(
      String programId, int week, Map<String, dynamic> context) async {
    final res = await _db.rpc('materialize_program_week',
        params: {'p_program_id': programId, 'p_week': week, 'p_context': context});
    return res is Map ? res.cast<String, dynamic>() : null;
  }

  // ── Coaching Communication Engine ────────────────────────
  // M17 · CC-1: the failures below were `catch (_)` — swallowed, unrecorded —
  // and the screens read the null/false as an answer. They are recorded; the
  // screens say a failure as one. (predictClient / recordPrediction are left:
  // their swallow is the SEC-R3 / Wave 3B-4 blocker awaiting the owner.)
  /// Assemble a weekly review + create a draft communication. Returns the
  /// deterministic brief + communication_id (text filled by generate step).
  Future<Map<String, dynamic>?> createWeeklyReview(String subjectId, String programId, int week) async {
    try {
      final res = await _db.rpc('create_weekly_review',
          params: {'p_subject': subjectId, 'p_program': programId, 'p_week': week});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e, st) {
      reportError('CoachProgramService.createWeeklyReview', e, st);
      return null;
    }
  }

  /// Ask the LLM to phrase the brief into coach + client text (grounded).
  Future<Map<String, dynamic>?> generateCommunication(String communicationId) async {
    try {
      final res = await _db.functions.invoke('generate-communication',
          body: {'communication_id': communicationId});
      final d = res.data;
      if (d is Map) return d.cast<String, dynamic>();
      return null;
    } catch (e, st) {
      reportError('CoachProgramService.generateCommunication', e, st);
      return null;
    }
  }

  Future<bool> updateCommunication(String id, String clientText, String coachText) async {
    try {
      await _db.rpc('update_communication',
          params: {'p_id': id, 'p_client_text': clientText, 'p_coach_text': coachText});
      return true;
    } catch (e, st) {
      reportError('CoachProgramService.updateCommunication', e, st);
      return false;
    }
  }

  Future<bool> sendCommunication(String id) async {
    try {
      await _db.rpc('send_communication', params: {'p_id': id});
      return true;
    } catch (e, st) {
      reportError('CoachProgramService.sendCommunication', e, st);
      return false;
    }
  }

  // ── Predictive Intelligence Engine ───────────────────────
  /// Deterministic outlook for a client: goal progress, predicted finish,
  /// confidence, plateau/injury/adherence risk, recovery forecast, alerts.
  Future<Map<String, dynamic>?> predictClient(String subjectId, {String? programId}) async {
    try {
      final res = await _db.rpc('predict_client',
          params: {'p_subject': subjectId, if (programId != null) 'p_program': programId});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (_) { return null; }
  }

  /// Compute + persist a prediction (history for prediction-vs-reality).
  Future<Map<String, dynamic>?> recordPrediction(String subjectId, {String? programId}) async {
    try {
      final res = await _db.rpc('record_prediction',
          params: {'p_subject': subjectId, if (programId != null) 'p_program': programId});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (_) { return null; }
  }

  // ── Continuous Coaching Engine ───────────────────────────
  /// Record a completed week's structured feedback (upsert by program+week).
  Future<bool> submitWeeklyFeedback(String programId, int week, Map<String, dynamic> data) async {
    lastError = null; // never report an earlier call's error
    try {
      await _db.from('weekly_feedback').upsert(
        {'program_id': programId, 'week': week, ...data},
        onConflict: 'program_id,week');
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CoachProgramService.submitWeeklyFeedback', e, st);
      return false;
    }
  }

  /// Deterministic coaching evaluation for a week's feedback → recommended action.
  Future<Map<String, dynamic>?> evaluateWeek(String programId, int week) async {
    try {
      final res = await _db.rpc('evaluate_week', params: {'p_program_id': programId, 'p_week': week});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e, st) {
      reportError('CoachProgramService.evaluateWeek', e, st);
      return null;
    }
  }

  /// Apply regeneration to FUTURE weeks (completed locked). Returns status +
  /// diff + version, or pending_approval if the change needs coach sign-off.
  Future<Map<String, dynamic>?> regenerateProgram(String programId, int week,
      {bool approved = false}) async {
    try {
      final res = await _db.rpc('regenerate_program',
          params: {'p_program_id': programId, 'p_week': week, 'p_approved': approved});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e, st) {
      reportError('CoachProgramService.regenerateProgram', e, st);
      return null;
    }
  }

  // ── Programs ────────────────────────────────────────────
  Future<List<Map<String, dynamic>>> getMyPrograms() async {
    final coachId = _db.auth.currentUser?.id;
    if (coachId == null) return [];
    final data = await _db
        .from('workout_programs')
        .select('*, program_workouts(count)')
        .eq('coach_id', coachId)
        .order('created_at', ascending: false);
    return List<Map<String, dynamic>>.from(data);
  }

  Future<Map<String, dynamic>> createProgram(Map<String, dynamic> data) async {
    final coachId = _db.auth.currentUser?.id;
    // M25 · S3 · REVIEW_S2 F2: as assignHabits, refuse rather than send: with
    // nobody signed in the insert went out with the anon key and a null
    // coach_id. createEngineProgram reaches this in the same turn, before any
    // await, and records it as its own failure.
    if (coachId == null) throw StateError('Not signed in — the program was not saved.');
    return await _db.from('workout_programs').insert({
      ...data,
      'coach_id': coachId,
    }).select().single();
  }

  Future<void> addWorkoutToProgram(String programId, Map<String, dynamic> workout) async {
    await _db.from('program_workouts').insert({
      ...workout,
      'program_id': programId,
    });
  }

  Future<List<Map<String, dynamic>>> getProgramWorkouts(String programId) async {
    final data = await _db
        .from('program_workouts')
        .select()
        .eq('program_id', programId)
        // Stated, not defaulted: postgrest-dart orders DESCENDING when
        // `ascending` is omitted, which read every program last week first and
        // each week Sunday first. `sort_order` is the day's index, Monday = 0.
        .order('week_number', ascending: true)
        .order('sort_order', ascending: true);
    return List<Map<String, dynamic>>.from(data);
  }

  // ── Program Builder edits (Module 31) ────────────────────
  //
  // DD-F6 (QAX-ERR-02): each write asks for the rows it changed. RLS filters a
  // row this coach may not change (or one already gone on another device) out
  // with no error, so a 0-row update or delete was reported as done -- and a
  // "deleted" program closed the builder. The builder's _write reports a throw.
  static void _changedOne(Object? rows, String what) {
    if ((rows as List).isEmpty) {
      throw StateError('$what: no row was changed (it is gone, or not yours)');
    }
  }

  Future<void> updateProgram(String programId, Map<String, dynamic> data) async {
    _changedOne(await _db.from('workout_programs').update(data).eq('id', programId).select('id'),
        'updateProgram');
  }

  Future<void> deleteProgram(String programId) async {
    // program_workouts cascade-delete via the FK ON DELETE CASCADE.
    _changedOne(await _db.from('workout_programs').delete().eq('id', programId).select('id'),
        'deleteProgram');
  }

  Future<void> updateWorkout(String workoutId, Map<String, dynamic> data) async {
    _changedOne(await _db.from('program_workouts').update(data).eq('id', workoutId).select('id'),
        'updateWorkout');
  }

  Future<void> deleteWorkout(String workoutId) async {
    _changedOne(await _db.from('program_workouts').delete().eq('id', workoutId).select('id'),
        'deleteWorkout');
  }


  // ── Assign program to client ─────────────────────────────
  Future<void> assignProgram(String programId, String clientId) async {
    final coachId = _db.auth.currentUser?.id;
    if (coachId == null) return;
    // M15: the new assignment is saved FIRST. Retiring the current one first
    // meant a failed insert left the client with no program at all, while the
    // coach read "Couldn't assign" as "nothing changed". Between the two writes
    // the client has two active rows for an instant; every reader takes the
    // newest (DD-B1: getMyAssignedProgram, the coach's client page, the roster),
    // which is this one.
    final inserted = await _db.from('workout_program_assignments').insert({
      'program_id': programId,
      'client_id': clientId,
      'coach_id': coachId,
      'start_date': DateTime.now().toIso8601String().split('T')[0],
      'current_week': 1,
      'status': 'active',
    }).select('id');
    final newId = (inserted as List).isEmpty ? null : inserted.first['id'];
    if (_db.auth.currentUser?.id != coachId) {
      // Another account signed in while the insert was out: the retire (and
      // the notice below) would go out as THEM, against their own rows for
      // this client. The new assignment is saved and newest wins; nothing
      // more is sent in another account's name (W20).
      reportError('CoachProgramService.assignProgram.retire',
          StateError('retiring the replaced program: the signed-in account changed'));
      return;
    }
    if (newId == null) {
      // Saved, but not handed back, so it cannot be told apart from the rows
      // to retire: an unfiltered retire would retire it too. The older rows
      // stay active and the newest still wins; recorded, not guessed.
      reportError('CoachProgramService.assignProgram.retire',
          StateError('the new assignment was not returned; nothing was retired'));
    } else {
      // Deactivate the client's other active assignments -- the filters as
      // before, sparing the row just saved. Reported, not thrown (independent
      // review, mission 15): the new assignment IS saved and is the one every
      // reader takes (newest wins), so a failed retire thrown from here read
      // "Couldn't assign the program" for a program that was assigned, and a
      // retry saved it again.
      try {
        await _db.from('workout_program_assignments')
            .update({'status': 'replaced'})
            .eq('client_id', clientId)
            .eq('status', 'active')
            .neq('id', newId);
      } catch (e) {
        reportError('CoachProgramService.assignProgram.retire', e);
      }
    }
    // The notice goes out as the coach who assigned, or not at all
    // (security review F3, mission 15): an account that signed in while the
    // retire was out would otherwise send it.
    if (_db.auth.currentUser?.id != coachId) {
      reportError('CoachProgramService.assignProgram.notify',
          StateError('client not notified: the signed-in account changed'));
      return;
    }
    // Best-effort, and reported: the change above is saved, and a failed
    // notification thrown from here read as a failed save (N3).
    try {
      await _db.from('notifications').insert({
        'recipient_id': clientId,
        'type': 'program_assigned',
        'title': 'New Workout Program',
        'body': 'Your coach has assigned you a new workout program. Check your training tab!',
        'read': false,
      });
    } catch (e) {
      reportError('CoachProgramService.assignProgram.notify', e);
    }
  }

  // ── Client reads their assigned program ──────────────────
  Future<Map<String, dynamic>?> getMyAssignedProgram() async {
    final clientId = _db.auth.currentUser?.id;
    if (clientId == null) return null;
    final assignment = await _db
        .from('workout_program_assignments')
        .select('*, workout_programs(*)')
        .eq('client_id', clientId)
        .eq('status', 'active')
        // DD-B1: more than one `active` row is reachable today -- [assignProgram]'s
        // "replace" runs under RLS and cannot see a row another coach (or the
        // self-guided generator, coach_id null) wrote, so a second coach's
        // assignment is inserted beside it. `.maybeSingle()` then THREW, and the
        // client's Home and Train program cards failed for good. The newest
        // assignment is the one the writer meant to replace the others with.
        // (The durable fix -- one active row, enforced server-side -- needs a
        // migration and an owner decision.)
        .order('assigned_at', ascending: false)
        .order('id', ascending: false) // a stable answer on equal timestamps
        .limit(1)
        .maybeSingle();
    if (assignment == null) return null;
    final programId = assignment['program_id'] as String;
    final workouts = await getProgramWorkouts(programId);
    return {...assignment, 'workouts': workouts};
  }

  /// The client's completed sessions of [program]'s training days — the map
  /// [getMyAssignedProgram] returns. Which of them count as finishing a day is
  /// decided in `program_schedule.dart`, not here.
  Future<List<Map<String, dynamic>>> getMyCompletedProgramSessions(
      Map<String, dynamic> program) async {
    final clientId = _db.auth.currentUser?.id;
    final ids = [
      for (final w in program['workouts'] as List? ?? [])
        if (w['id'] is String) w['id'] as String,
    ];
    if (clientId == null || ids.isEmpty) return [];
    final rows = await _db
        .from('workout_sessions')
        .select('workout_id, status, completed_at')
        .eq('user_id', clientId)
        .eq('status', 'completed')
        .inFilter('workout_id', ids);
    return List<Map<String, dynamic>>.from(rows as List);
  }

  // ── Today's workout for client ───────────────────────────
  Future<Map<String, dynamic>?> getTodaysWorkout() async {
    final program = await getMyAssignedProgram();
    if (program == null) return null;
    final workouts = program['workouts'] as List<Map<String, dynamic>>? ?? [];
    final currentWeek = program['current_week'] as int? ?? 1;
    final today = _dayName(DateTime.now().weekday);
    final todayWorkout = workouts.where((w) =>
      w['week_number'] == currentWeek && w['day_of_week'] == today
    ).firstOrNull;
    return todayWorkout;
  }

  String _dayName(int weekday) {
    const days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
    return days[weekday - 1];
  }

  // ── Assign nutrition plan ────────────────────────────────
  Future<void> assignNutritionPlan(String clientId, {
    required int calories,
    required int protein,
    required int carbs,
    required int fat,
    int? waterOz,
    String? notes,
  }) async {
    final coachId = _db.auth.currentUser?.id;
    if (coachId == null) return;
    // One RPC, not deactivate-then-insert. The two statements used to run
    // independently, so a failure between them left the client with NO active
    // plan — and every reader answers that with the hard-coded default macros
    // rather than an error (I-NUT-04). `assign_nutrition_plan` (migration 131)
    // supersedes and inserts in one transaction, under the partial unique
    // index that makes two active rows impossible. coach_id is taken from
    // auth.uid() inside the function, so it is not passed here.
    await _db.rpc('assign_nutrition_plan', params: {
      'p_client_id': clientId,
      'p_calories_target': calories,
      'p_protein_g': protein,
      'p_carbs_g': carbs,
      'p_fat_g': fat,
      'p_water_target_oz': waterOz,
      'p_notes': notes,
    });
    // M25 · X-4 · the notice goes out as the coach who saved the plan, or not
    // at all, as assignProgram's (security review F3, mission 15).
    if (_db.auth.currentUser?.id != coachId) {
      reportError('CoachProgramService.assignNutritionPlan.notify',
          StateError('client not notified: the signed-in account changed'));
      return;
    }
    // Best-effort, and reported: the change above is saved, and a failed
    // notification thrown from here read as a failed save (N3).
    try {
      await _db.from('notifications').insert({
        'recipient_id': clientId,
        'type': 'nutrition_assigned',
        'title': 'Nutrition Plan Updated',
        'body': 'Your coach has set your nutrition targets. Check your nutrition tab!',
        'read': false,
      });
    } catch (e) {
      reportError('CoachProgramService.assignNutritionPlan.notify', e);
    }
  }

  /// Coach: the active nutrition plan for a specific client (to pre-fill the sheet).
  Future<Map<String, dynamic>?> getClientNutritionPlan(String clientId) async {
    return await _db
        .from('client_nutrition_plans')
        .select()
        .eq('client_id', clientId)
        .eq('is_active', true)
        .maybeSingle();
  }

  /// Coach: the active habits assigned to a specific client (to pre-fill the sheet).
  Future<List<Map<String, dynamic>>> getClientHabits(String clientId) async {
    final rows = await _db
        .from('client_habits')
        .select()
        .eq('client_id', clientId)
        .eq('is_active', true);
    return List<Map<String, dynamic>>.from(rows);
  }

  Future<Map<String, dynamic>?> getMyNutritionPlan() async {
    final clientId = _db.auth.currentUser?.id;
    if (clientId == null) return null;
    return await _db
        .from('client_nutrition_plans')
        .select()
        .eq('client_id', clientId)
        .eq('is_active', true)
        .maybeSingle();
  }

  // ── Assign habits ────────────────────────────────────────
  Future<void> assignHabits(String clientId, List<Map<String, dynamic>> habits) async {
    final coachId = _db.auth.currentUser?.id;
    // Refuse rather than no-op: the caller would otherwise announce "Habits assigned!".
    if (coachId == null) throw StateError('Not signed in — habits were not assigned.');
    await _db.from('client_habits')
        .update({'is_active': false})
        .eq('client_id', clientId)
        .eq('is_active', true);
    // M25 · X-3 · P0-FL-59d: the switch-off is a wait in which someone else
    // can sign in (or nobody). The new habits and the notice go out as the
    // coach who started, or not at all; nothing is assigned, so it refuses as
    // it does with nobody signed in. (The switch-off already ran as that
    // coach: the client is left with no active habits, as before this check.)
    if (_db.auth.currentUser?.id != coachId) {
      throw StateError('habits were not assigned: the signed-in account changed');
    }
    final rows = habits.map((h) => {
      ...h,
      'client_id': clientId,
      'coach_id': coachId,
      'is_active': true,
    }).toList();
    await _db.from('client_habits').insert(rows);
    // The habits are assigned; the notice goes out as the coach who assigned
    // them, or not at all, as assignProgram's.
    if (_db.auth.currentUser?.id != coachId) {
      reportError('CoachProgramService.assignHabits.notify',
          StateError('client not notified: the signed-in account changed'));
      return;
    }
    // Best-effort, and reported: the change above is saved, and a failed
    // notification thrown from here read as a failed save (N3).
    try {
      await _db.from('notifications').insert({
        'recipient_id': clientId,
        'type': 'habits_assigned',
        'title': 'Habits Assigned',
        'body': 'Your coach has set your daily habit targets. Start tracking today!',
        'read': false,
      });
    } catch (e) {
      reportError('CoachProgramService.assignHabits.notify', e);
    }
  }

  Future<List<Map<String, dynamic>>> getMyHabits() async {
    final clientId = _db.auth.currentUser?.id;
    if (clientId == null) return [];
    final habits = await _db
        .from('client_habits')
        .select()
        .eq('client_id', clientId)
        .eq('is_active', true)
        .order('assigned_at');
    return List<Map<String, dynamic>>.from(habits);
  }

  // ── Log habit completion ─────────────────────────────────
  Future<void> logHabit(String habitId, {double value = 1, bool completed = true}) async {
    final userId = _db.auth.currentUser?.id;
    if (userId == null) return;
    final today = DateTime.now().toIso8601String().split('T')[0];
    await _db.from('habit_logs').upsert({
      'habit_id': habitId,
      'user_id': userId,
      'logged_date': today,
      'value': value,
      'completed': completed,
      'logged_at': DateTime.now().toUtc().toIso8601String(),
    }, onConflict: 'habit_id,logged_date');
  }

  Future<List<Map<String, dynamic>>> getTodayHabitLogs() async {
    final userId = _db.auth.currentUser?.id;
    if (userId == null) return [];
    final today = DateTime.now().toIso8601String().split('T')[0];
    final data = await _db
        .from('habit_logs')
        .select()
        .eq('user_id', userId)
        .eq('logged_date', today);
    return List<Map<String, dynamic>>.from(data);
  }

  // Returns current streak per habit_id, calculated from the last 90 days of logs.
  Future<Map<String, int>> getHabitStreaks() async => {
        for (final e in (await getHabitHistory()).entries) e.key: e.value.streak,
      };

  /// Each habit's completed days (`yyyy-mm-dd`) in the last 90 days and the
  /// streak they make.
  ///
  /// M19 · WN-1: the days are what a habit row counts ("3 of 7 this week");
  /// they were read here and thrown away, and every row said 0 of 7.
  /// M19 · WN-2: read page by page (`readAllRows`). One request answers at
  /// most 1000 rows, so with 12 habits done daily the oldest days were cut
  /// off and a long streak counted short.
  Future<Map<String, ({Set<String> days, int streak})>> getHabitHistory() async {
    final userId = _db.auth.currentUser?.id;
    if (userId == null) return {};
    final since = DateTime.now().subtract(const Duration(days: 90));
    final logs = await readAllRows(() => _db
        .from('habit_logs')
        .select('id, habit_id, logged_date, completed')
        .eq('user_id', userId)
        .gte('logged_date', since.toIso8601String().split('T')[0])
        .order('logged_date', ascending: false)
        .order('id', ascending: true));

    final completedDates = <String, Set<String>>{};
    for (final log in logs) {
      if (log['completed'] == true) {
        final id = log['habit_id'] as String;
        final date = log['logged_date'] as String;
        completedDates.putIfAbsent(id, () => {}).add(date);
      }
    }

    final now = DateTime.now();
    return {
      for (final entry in completedDates.entries)
        entry.key: (days: entry.value, streak: habitStreakFrom(entry.value, now)),
    };
  }

  Future<void> addCustomHabit({
    required String name,
    required String emoji,
    required String category,
    required int targetValue,
    required String unit,
  }) async {
    final userId = _db.auth.currentUser?.id;
    if (userId == null) return;
    await _db.from('client_habits').insert({
      'client_id': userId,
      'name': name,
      'emoji': emoji,
      'category': category,
      'target_value': targetValue,
      'unit': unit,
      'is_active': true,
    });
  }

  /// Coach: has this client PAID for a plan with me? True if there's an active
  /// coach/package subscription or a paid one-time package payment between us.
  /// Coaches can only assign work once this is true.
  ///
  /// A failed read THROWS (P0-FL-12). It used to answer false, and the client
  /// page then said "Coaching services unlock once this client subscribes…"
  /// about a client who may well have subscribed: a failure shown as a fact.
  /// The rule itself (what unlocks the services) is unchanged.
  Future<bool> clientHasPaidPlan(String clientId) async {
    final coachId = _db.auth.currentUser?.id;
    if (coachId == null) return false;
    try {
      final sub = await _db
          .from('subscriptions')
          .select('id')
          .eq('user_id', clientId)
          .eq('coach_id', coachId)
          .inFilter('kind', ['coach', 'package_monthly'])
          .inFilter('status', ['active', 'trialing'])
          .limit(1)
          .maybeSingle();
      if (sub != null) return true;
      final pay = await _db
          .from('payments')
          .select('id')
          .eq('user_id', clientId)
          .eq('coach_id', coachId)
          .eq('kind', 'package')
          .eq('status', 'paid')
          .limit(1)
          .maybeSingle();
      return pay != null;
    } catch (e, s) {
      reportError('CoachProgramService.clientHasPaidPlan', e, s);
      rethrow;
    }
  }
}
