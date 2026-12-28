import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/finite_number.dart';
import '../../../core/utils/read_all_rows.dart';
import 'models/exercise_model.dart';
import 'models/workout_model.dart';
import 'models/workout_log_model.dart';
import 'workout_session_store.dart' show requireWorkoutOwner;
import '../../dashboard/domain/workout_streak.dart';
import '../domain/workout_day.dart';
import '../domain/exercise_identity.dart';

class WorkoutService {
  /// [owner]: the member whose live workout this instance writes for. Null for
  /// the read-only uses; a write then belongs to whoever was signed in when it
  /// was asked for.
  WorkoutService({this.owner});

  final String? owner;

  // Resolved on use, not in the constructor: the sample workout/exercise
  // catalogue below needs no client, so constructing the service must not
  // require an initialised Supabase instance.
  SupabaseClient get _supabase => Supabase.instance.client;

  String? get _uid => _supabase.auth.currentUser?.id;

  // ── Sample data (fallback when no assigned program) ───────────────────────

  List<Exercise> getSampleExercises() => [
    Exercise(id: '1', name: 'Barbell Squat', category: 'Strength', muscleGroup: 'Legs', equipment: 'Barbell', difficulty: 'Intermediate', description: 'A compound lower body exercise.', instructions: ['Stand with feet shoulder-width apart', 'Lower your body until thighs are parallel', 'Drive through heels to stand']),
    Exercise(id: '2', name: 'Bench Press', category: 'Strength', muscleGroup: 'Chest', equipment: 'Barbell', difficulty: 'Intermediate', description: 'A compound upper body push exercise.', instructions: ['Lie on bench with feet flat', 'Grip bar slightly wider than shoulders', 'Lower bar to chest then press up']),
    Exercise(id: '3', name: 'Deadlift', category: 'Strength', muscleGroup: 'Back', equipment: 'Barbell', difficulty: 'Advanced', description: 'A fundamental compound pulling exercise.', instructions: ['Stand with feet hip-width apart', 'Hinge at hips and grip the bar', 'Drive hips forward to stand tall']),
    Exercise(id: '4', name: 'Pull Up', category: 'Strength', muscleGroup: 'Back', equipment: 'Bodyweight', difficulty: 'Intermediate', description: 'Upper body pulling movement.', instructions: ['Hang from bar with overhand grip', 'Pull chest to bar', 'Lower with control']),
    Exercise(id: '5', name: 'Dumbbell Lunges', category: 'Strength', muscleGroup: 'Legs', equipment: 'Dumbbells', difficulty: 'Beginner', description: 'Unilateral lower body exercise.', instructions: ['Hold dumbbells at sides', 'Step forward and lower back knee', 'Push back to start']),
    Exercise(id: '6', name: 'Plank', category: 'Core', muscleGroup: 'Core', equipment: 'Bodyweight', difficulty: 'Beginner', description: 'Isometric core stability exercise.', instructions: ['Start in push-up position', 'Hold body in straight line', 'Breathe steadily throughout']),
    Exercise(id: '7', name: 'Hip Thrust', category: 'Strength', muscleGroup: 'Glutes', equipment: 'Barbell', difficulty: 'Intermediate', description: 'Glute isolation exercise.', instructions: ['Sit against bench with bar over hips', 'Drive hips up to full extension', 'Squeeze glutes at top']),
    Exercise(id: '8', name: 'Romanian Deadlift', category: 'Strength', muscleGroup: 'Hamstrings', equipment: 'Barbell', difficulty: 'Intermediate', description: 'Hamstring focused hinge movement.', instructions: ['Stand with feet hip-width', 'Hinge forward keeping back flat', 'Feel stretch in hamstrings then return']),
  ];

  List<Workout> getSampleWorkouts() {
    final ex = getSampleExercises();
    return [
      Workout(id: '1', title: 'Full Body Strength', description: 'A complete full body workout targeting all major muscle groups.', estimatedDuration: 45, difficulty: 'Intermediate', category: 'Strength', coachName: 'Coach Sarah', exercises: [
        WorkoutExercise(exercise: ex[0], sets: [WorkoutSet(setNumber: 1, reps: 8, weightKg: 60, restSeconds: 90), WorkoutSet(setNumber: 2, reps: 8, weightKg: 60, restSeconds: 90), WorkoutSet(setNumber: 3, reps: 8, weightKg: 60, restSeconds: 90)]),
        WorkoutExercise(exercise: ex[1], sets: [WorkoutSet(setNumber: 1, reps: 10, weightKg: 50, restSeconds: 90), WorkoutSet(setNumber: 2, reps: 10, weightKg: 50, restSeconds: 90)]),
        WorkoutExercise(exercise: ex[5], sets: [WorkoutSet(setNumber: 1, reps: 30, weightKg: 0, restSeconds: 60), WorkoutSet(setNumber: 2, reps: 30, weightKg: 0, restSeconds: 60)]),
      ]),
      Workout(id: '2', title: 'Glute and Hamstring Focus', description: 'Target your posterior chain with this focused lower body session.', estimatedDuration: 50, difficulty: 'Intermediate', category: 'Strength', coachName: 'Coach Sarah', exercises: [
        WorkoutExercise(exercise: ex[6], sets: [WorkoutSet(setNumber: 1, reps: 12, weightKg: 80, restSeconds: 90), WorkoutSet(setNumber: 2, reps: 12, weightKg: 80, restSeconds: 90), WorkoutSet(setNumber: 3, reps: 12, weightKg: 80, restSeconds: 90)]),
        WorkoutExercise(exercise: ex[7], sets: [WorkoutSet(setNumber: 1, reps: 10, weightKg: 60, restSeconds: 90), WorkoutSet(setNumber: 2, reps: 10, weightKg: 60, restSeconds: 90)]),
      ]),
      // Example with superset
      Workout(id: '3', title: 'Upper Body + Core Circuit', description: 'Superset and circuit combo for upper body and core.', estimatedDuration: 40, difficulty: 'Advanced', category: 'Strength', coachName: 'Coach Sarah', exercises: [
        WorkoutExercise(exercise: ex[2], sets: [WorkoutSet(setNumber: 1, reps: 5, weightKg: 100, restSeconds: 120), WorkoutSet(setNumber: 2, reps: 5, weightKg: 100, restSeconds: 120)]),
        WorkoutExercise(exercise: ex[3], sets: [WorkoutSet(setNumber: 1, reps: 8, weightKg: 0, restSeconds: 60), WorkoutSet(setNumber: 2, reps: 8, weightKg: 0, restSeconds: 60)], isSuperset: true, supersetGroup: 'A'),
        WorkoutExercise(exercise: ex[1], sets: [WorkoutSet(setNumber: 1, reps: 10, weightKg: 40, restSeconds: 60), WorkoutSet(setNumber: 2, reps: 10, weightKg: 40, restSeconds: 60)], isSuperset: true, supersetGroup: 'A'),
        WorkoutExercise(exercise: ex[5], sets: [WorkoutSet(setNumber: 1, reps: 45, weightKg: 0, restSeconds: 30), WorkoutSet(setNumber: 2, reps: 45, weightKg: 0, restSeconds: 30), WorkoutSet(setNumber: 3, reps: 45, weightKg: 0, restSeconds: 30)], isCircuit: true, circuitGroup: 'C1', circuitRounds: 3),
        WorkoutExercise(exercise: ex[4], sets: [WorkoutSet(setNumber: 1, reps: 12, weightKg: 15, restSeconds: 30), WorkoutSet(setNumber: 2, reps: 12, weightKg: 15, restSeconds: 30), WorkoutSet(setNumber: 3, reps: 12, weightKg: 15, restSeconds: 30)], isCircuit: true, circuitGroup: 'C1', circuitRounds: 3),
      ]),
    ];
  }

  // ── Session management ────────────────────────────────────────────────────

  Future<void> logWorkout(WorkoutLog log) async {
    final uid = owner ?? _uid;
    if (uid == null) return;
    requireWorkoutOwner(_supabase, uid, 'filing a workout');
    // Throws on failure: the caller decides whether the workout was filed, and
    // it can only do that if it hears about it.
    await _supabase.from('workout_logs').insert({
      'user_id': uid,
      'workout_title': log.workoutTitle,
      'duration_minutes': log.durationMinutes ?? 0,
      'calories_burned': log.caloriesBurned ?? 0,
      'category': log.category ?? 'Strength',
      'notes': log.notes ?? '',
      'completed_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  /// Records what the client did on one set.
  ///
  /// **The identity of a logged set is `(session_id, set_id)` and nothing
  /// else.** It is not the exercise's name, and it is not the set number.
  /// Those are recorded *attributes* of what was performed — useful for
  /// history and PR lookups, meaningless as a key:
  ///
  ///  * a workout may prescribe the same movement twice, so two sets can
  ///    legitimately share a name and a set number;
  ///  * swapping an exercise changes the name while the client is mid-session,
  ///    so a name-keyed update matches nothing, falls through to an insert, and
  ///    collides with the row already written under that set's identity
  ///    (`uq_workout_set_logs_set_identity`, 23505).
  ///
  /// Keying on `set_id` — the identity migration 106 introduced and migration
  /// 120 made the only one — removes both. rpe/notes/tempo are always written
  /// (null when blank) so an edit can clear them. Errors propagate so the
  /// caller can surface them; a swallowed save is a lost set.
  Future<void> saveSetLog({
    required String sessionId,
    required String exerciseName,
    /// The exercise *instance* this set belongs to — identity of the slot in
    /// the workout, not of the library movement.
    required String exerciseInstanceId,
    /// Reference to the library exercise performed. A recorded attribute.
    String? libraryExerciseId,
    /// Identity of the set this row records, from the workout definition.
    required String setId,
    required int setNumber,
    required int reps,
    required double weightKg,
    double? rpe,
    String? notes,
    String? tempo,
    // Whether the client confirmed this set. A row is written for an edited
    // set too, so this is what separates a recorded result from a set that is
    // merely filled in (migration 104).
    required bool completed,
  }) async {
    // Whose set this is, fixed before anything is awaited or queued behind an
    // earlier save — never a fresh read at the moment of sending (P0-FL-59b).
    final uid = owner ?? _uid;
    if (uid == null) return;
    if (setId.isEmpty) {
      // Refused rather than written under a guessed key. A row with no
      // identity cannot be read back onto its set, and inserting one would
      // resurrect exactly the ordinal-keyed behaviour this replaced.
      throw ArgumentError.value(
          setId, 'setId', 'a set log must carry the identity of the set it records');
    }
    // Saves of ONE set run one after another, in the order they were asked for.
    // The screen fires a save on every edit and on confirm without awaiting, so
    // two saves of a set overlapped: both updates found no row, both inserted,
    // and the later insert failed 23505 -- losing its values (often the
    // confirmation itself) and telling the client "Could not save set."
    final key = '$sessionId/$setId';
    final previous = _setSaves[key] ?? Future<void>.value();
    final save = previous
        .then((_) {}, onError: (Object _) {})  // an earlier failure was already reported
        .then((_) => _writeSetLog(
              uid: uid, sessionId: sessionId, setId: setId,
              exerciseName: exerciseName, exerciseInstanceId: exerciseInstanceId,
              libraryExerciseId: libraryExerciseId, setNumber: setNumber,
              reps: reps, weightKg: weightKg, rpe: rpe, notes: notes,
              tempo: tempo, completed: completed));
    _setSaves[key] = save;
    try {
      await save;
    } finally {
      if (identical(_setSaves[key], save)) _setSaves.remove(key);
    }
  }

  /// The save currently queued last for each `session/set`.
  final Map<String, Future<void>> _setSaves = {};

  Future<void> _writeSetLog({
    required String uid,
    required String sessionId,
    required String setId,
    required String exerciseName,
    required String exerciseInstanceId,
    required String? libraryExerciseId,
    required int setNumber,
    required int reps,
    required double weightKg,
    required double? rpe,
    required String? notes,
    required String? tempo,
    required bool completed,
  }) async {
    final cleanNotes = (notes != null && notes.isNotEmpty) ? notes : null;
    final payload = {
      'exercise_name': exerciseName,
      'exercise_instance_id': exerciseInstanceId,
      'exercise_id': libraryExerciseId,
      'set_number': setNumber,
      'reps': reps,
      'weight_kg': weightKg,
      'rpe': rpe,
      'notes': cleanNotes,
      'tempo': tempo,
      'completed': completed,
    };
    // Update-or-insert on the identity. Done as update-then-insert rather than
    // a PostgREST upsert so it works against databases where the partial unique
    // index on (session_id, set_id) cannot serve as an ON CONFLICT target.
    // ONE update expression, used for the first try and for the fallback below,
    // so this remains a single write site for the schema contract guard.
    Future<List<dynamic>> updateRow() {
      requireWorkoutOwner(_supabase, uid, 'saving a set');
      return _supabase
          .from('workout_set_logs')
          .update(payload)
          .eq('session_id', sessionId)
          .eq('set_id', setId)
          .select('id');
    }

    final existing = await updateRow();
    if (existing.isEmpty) {
      requireWorkoutOwner(_supabase, uid, 'saving a set');
      try {
        await _supabase.from('workout_set_logs').insert({
          ...payload,
          'session_id': sessionId,
          'user_id': uid,
          'set_id': setId,
        });
      } on PostgrestException catch (e) {
        // Another writer (a second device, a restore) created this set's row
        // between our update and our insert. The row exists now: update it.
        if (e.code != '23505') rethrow;
        // ...unless it is not ours to update. Then nothing was saved, and
        // saying otherwise loses the set.
        if ((await updateRow()).isEmpty) {
          throw StateError('saving a set: the row for this set was not updated');
        }
      }
    }
  }

  /// Returns {exerciseInstanceId: [{set_id, set_number, completed, reps,
  /// weight, rpe, notes}]} for every set logged in a session, so resuming restores what the
  /// client entered *and* which sets they actually confirmed.
  ///
  /// `set_id` is the set's own identity and is what the restore path attaches
  /// a row by; `set_number` is carried alongside it for rows written before
  /// migration 106, and for display. Grouping is by `exercise_instance_id`, so
  /// a workout prescribing the same movement twice keeps the two instances'
  /// sets apart.
  ///
  /// Rows written before migration 104 have no completion flag; they are read
  /// as completed, which is how the app has always treated them.
  ///
  /// Read errors propagate. Returning an empty map for a failed read is
  /// indistinguishable from "this session has no sets", which would show a
  /// resumed workout as untouched and invite the client to redo logged work;
  /// the restore path turns a raised error into a recovery state instead.
  Future<Map<String, List<Map<String, dynamic>>>> getSessionCompletedSets(String sessionId) async {
    final rows = await _supabase
        .from('workout_set_logs')
        .select()
        .eq('session_id', sessionId)
        // Ascending explicitly: postgrest-dart's `order` defaults to
        // DESCENDING (unlike the JS client), which is what made a resumed
        // workout come back set 3, 2, 1 and re-seat each set's
        // weight/reps/RPE/notes onto the wrong row.
        .order('set_number', ascending: true);
    final result = <String, List<Map<String, dynamic>>>{};
    for (final row in (rows as List)) {
      // Instance identity first; the library id and the name are the
      // pre-instance fallbacks, in that order.
      final exId = row['exercise_instance_id'] as String? ??
          row['exercise_id'] as String? ??
          row['exercise_name'] as String? ??
          '';
      result.putIfAbsent(exId, () => []).add({
        'completed': row['completed'] != false,
        'reps': row['reps'],
        // M24-NF-R2: NaN and ±Infinity arrive as strings and threw at every
        // `as num?` reader of a resumed set (its row, Finish's Volume, the
        // next save). Unreadable is read as missing, the rule each of those
        // already has; so the next save of such a set writes what a missing
        // weight writes (the prescription, or 0), as for a stored null.
        'weight': finiteNumberOrNull(
            row['weight_kg'], 'workout_set_logs.weight_kg ${row['id']}'),
        // M24-NF-RPE: the same for `rpe` (numeric, no CHECK), read by the
        // set's row, its next save and its correction dialog. Unreadable is
        // missing, so the next save writes no RPE, as for a stored null.
        'rpe': finiteNumberOrNull(
            row['rpe'], 'workout_set_logs.rpe ${row['id']}'),
        'notes': row['notes'],
        'set_id': row['set_id'],
        'set_number': row['set_number'],
        'exercise_instance_id': row['exercise_instance_id'],
      });
    }
    return result;
  }

  // ── History ───────────────────────────────────────────────────────────────

  // These two read errors propagate (A-G5's rule, below). They answered [], so
  // offline Workout History said "No workouts yet — complete your first
  // workout" and an expanded session "No per-set data recorded"; the screen's
  // "Could not load history" and "Failed to load sets" could never show.
  Future<List<Map<String, dynamic>>> getWorkoutHistory({int limit = 20}) async {
    final uid = _uid;
    if (uid == null) return [];
    {
      final data = await _supabase
          .from('workout_sessions')
          .select()
          .eq('user_id', uid)
          .eq('status', 'completed')
          .order('completed_at', ascending: false)
          .limit(limit);
      return List<Map<String, dynamic>>.from(data as List);
    }
  }

  /// The sets a past session RECORDS as done, for Workout History.
  ///
  /// C-APP-02 · `completed = false` rows are left out. Editing a set writes its
  /// row before the client confirms it (an empty weight filled with the
  /// prescribed load), so listing every row showed sets that were typed into
  /// and never done — while records, volume, progression and the finish dialog
  /// all count confirmed sets only (104). A row from before 104 has no flag and
  /// is read as done, as everywhere else.
  Future<List<Map<String, dynamic>>> getSessionSetLogs(String sessionId) async {
    {
      final data = await _supabase
          .from('workout_set_logs')
          .select()
          .eq('session_id', sessionId)
          // Ascending explicitly — see getSessionCompletedSets: the default is
          // descending, which showed a past session's sets in reverse.
          .order('exercise_name', ascending: true)
          .order('set_number', ascending: true);
      return [
        for (final row in data as List)
          if ((row as Map)['completed'] != false) Map<String, dynamic>.from(row),
      ];
    }
  }

  // ── Exercise identity (OD-34 foundation, migration 227) ───────────────────
  //
  // Records, progress and the logged-exercise list group sets by the library
  // key `library_exercise_id` where a row has one (exercise_identity.dart).
  // The column exists from migration 227 on; against a database without it the
  // read is repeated without the column and every row groups by name, exactly
  // as before -- so this app works on either side of the migration.

  /// True for PostgREST's "that column does not exist" (42703 / PGRST204).
  static bool isMissingKeyColumn(Object e) =>
      e is PostgrestException &&
      (e.code == '42703' || e.code == 'PGRST204') &&
      e.message.contains(kLibraryExerciseId);

  /// [stillMine], when given, is asked before every later page and before the
  /// read without the key column (M33 · PK-1): it throws once the account the
  /// read started for has left.
  Future<List<Map<String, dynamic>>> _readWithKey(
      String cols,
      PostgrestTransformBuilder<PostgrestList> Function(String cols) query,
      {void Function()? stillMine}) async {
    try {
      return await readAllRows(() => query('$cols, $kLibraryExerciseId'),
          beforeNextPage: stillMine);
    } catch (e) {
      if (!isMissingKeyColumn(e)) rethrow;
      stillMine?.call();
      return await readAllRows(() => query(cols), beforeNextPage: stillMine);
    }
  }

  // ── Progression data for a single exercise ────────────────────────────────

  /// Returns list of {date, max_weight, total_volume, sets_count} sorted by date asc.
  ///
  /// P0-FL-18 — this read and the four below (logged exercise names, own PRs,
  /// a client's PRs, a client's recent sessions) record a failure and RETHROW
  /// (F-15's rule). They answered `[]`, so a failed read was drawn as "No data
  /// yet", "No personal records yet" and "No sessions recorded"; each consumer
  /// now has an error arm with Try again.
  // Records, progression, volume and the logged-exercise list count only sets
  // the client CONFIRMED (`completed`, 104). Editing a set writes a row with
  // `completed: false` — an empty weight is filled with the prescribed load —
  // so a 140 kg deadlift typed into and never done showed as a 140 kg PR.
  Future<List<Map<String, dynamic>>> getExerciseProgression(String exerciseName) async {
    final uid = _uid;
    if (uid == null) return [];
    // M33 · PK-1 (D6): the member this read started for has left (another
    // account signed in, or nobody is): nothing more is asked as them. Asked
    // after every read and before every later page, as the compliance roster
    // does (M24 · M22-C08-F6); the answer would be thrown away anyway
    // (`exerciseProgressionProvider` watches `currentUserProvider`).
    void stillMine() {
      if (_uid != uid) {
        throw StateError(
            'exercise progression: the signed-in account changed');
      }
    }
    try {
      // Every set, not the first 1000 (C-APP-04). The exercise is the name's
      // identity (227): its keyed sets under any spelling, plus unkeyed sets
      // of a name logged under that key -- see exercise_identity.dart.
      const cols = 'id, exercise_name, weight_kg, reps, logged_at';
      // Explicit direction — the default is descending. The rows are
      // regrouped by date and re-sorted below, so this only makes the
      // stated "sorted by date asc" contract true of the query as well.
      PostgrestFilterBuilder<PostgrestList> base(String c) => _supabase
          .from('workout_set_logs')
          .select(c)
          .eq('user_id', uid)
          .eq('completed', true);
      final byName = await _readWithKey(cols, (c) => base(c)
          .eq('exercise_name', exerciseName)
          .order('logged_at', ascending: true)
          .order('id', ascending: true), stillMine: stillMine);
      stillMine();
      final keys = <String>{
        for (final r in byName)
          if (libraryKeyOf(r) != null) libraryKeyOf(r)!,
      };
      final all = <Map<String, dynamic>>[...byName];
      final seen = <String>{
        for (final r in byName)
          if (r['id'] != null) '${r['id']}',
      };
      if (keys.isNotEmpty) {
        final byKey = await readAllRows(() => base('$cols, $kLibraryExerciseId')
            .inFilter(kLibraryExerciseId, keys.toList())
            .order('id', ascending: true), beforeNextPage: stillMine);
        stillMine();
        final names = {for (final r in byKey) r['exercise_name'] as String? ?? ''}
          ..remove(exerciseName);
        final legacy = names.isEmpty
            ? const <Map<String, dynamic>>[]
            : await readAllRows(() => base('$cols, $kLibraryExerciseId')
                .inFilter('exercise_name', names.toList())
                .isFilter(kLibraryExerciseId, null)
                .order('id', ascending: true), beforeNextPage: stillMine);
        for (final r in [...byKey, ...legacy]) {
          if (r['id'] == null || seen.add('${r['id']}')) all.add(r);
        }
      }
      // No key among them: the name's own rows, exactly as before 227.
      final rows = keys.isEmpty ? byName : rowsOfExercise(all, exerciseName);
      final grouped = <String, Map<String, dynamic>>{};
      for (final row in rows) {
        // The member's own day (#81's rule): the first ten characters are the
        // UTC date, so an evening session in New York was plotted on tomorrow
        // and one that crossed UTC midnight became two points.
        final date = localWorkoutDate(row['logged_at'] as String);
        // M24 · M23-NF-04: NaN/±Infinity (sent as strings) threw and the
        // chart could not load; read as a missing weight (0).
        final weight = finiteNumberOrNull(
                row['weight_kg'], 'workout_set_logs.weight_kg ${row['id']}') ??
            0.0;
        final reps = (row['reps'] as int?) ?? 0;
        if (!grouped.containsKey(date)) {
          grouped[date] = {'date': date, 'max_weight': 0.0, 'total_volume': 0.0, 'sets_count': 0};
        }
        grouped[date]!['max_weight'] = (grouped[date]!['max_weight'] as double) < weight
            ? weight : grouped[date]!['max_weight'];
        grouped[date]!['total_volume'] = (grouped[date]!['total_volume'] as double) + weight * reps;
        grouped[date]!['sets_count'] = (grouped[date]!['sets_count'] as int) + 1;
      }
      return grouped.values.toList()..sort((a, b) => (a['date'] as String).compareTo(b['date'] as String));
    } catch (e, st) {
      reportError('WorkoutService.getExerciseProgression', e, st);
      rethrow;
    }
  }

  /// Returns all distinct exercise names this user has logged
  Future<List<String>> getLoggedExerciseNames() async {
    final uid = _uid;
    if (uid == null) return [];
    try {
      // One entry per exercise (227): two spellings of one keyed exercise
      // are listed once, under the name used most. `id`: see
      // getTotalVolumeLifted (M24 · M23-NF-05).
      final rows = await _readWithKey('id, exercise_name', (c) => _supabase
          .from('workout_set_logs')
          .select(c)
          .eq('user_id', uid)
          .eq('completed', true)
          .order('id', ascending: true));
      return loggedExerciseNamesByIdentity(rows);
    } catch (e, st) {
      reportError('WorkoutService.getLoggedExerciseNames', e, st);
      rethrow;
    }
  }

  // ── Stats ─────────────────────────────────────────────────────────────────
  // A-G5 (root cause). `train_hub_screen` already renders
  // `error: (_, __) => '—'` for these tiles, with the note: "Showing '0' told
  // the member their streak was broken when the app had simply failed to ask."
  //
  // That arm could never run. This catch turned the failure into `0` before it
  // reached the FutureProvider, so the AsyncValue was always `AsyncData(0)` —
  // the repair had been made at the presentation layer, over a service that
  // destroyed the signal it needed. A-G5 has been green while guarding a
  // branch nothing could reach.
  //
  // A signed-out user is still `0`: that is a real answer, not a failure.

  Future<int> getWeeklyWorkoutCount() async {
    final uid = _uid;
    if (uid == null) return 0;
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day - now.weekday + 1);
    final data = await _supabase
        .from('workout_logs')
        .select('id')
        .eq('user_id', uid)
        // The instant of local Monday midnight. A zoneless string is read as
        // UTC, so the week began at Monday 00:00 UTC, not the user's Monday.
        .gte('completed_at', start.toUtc().toIso8601String());
    return (data as List).length;
  }

  Future<int> getCurrentStreak() async {
    final uid = _uid;
    if (uid == null) return 0;
    // Every workout (C-APP-05): the newest 30 rows capped the streak at 30
    // days -- fewer for a member who trains twice a day.
    // `id`: see getTotalVolumeLifted (M24 · M23-NF-05).
    final data = await readAllRows(() => _supabase
        .from('workout_logs')
        .select('id, completed_at')
        .eq('user_id', uid)
        .order('completed_at', ascending: false)
        .order('id', ascending: false));
    // The rule the coach's view of this client, the habit streak and the
    // activity streak keep: consecutive LOCAL days, a day with two sessions is
    // one day, and the run must reach today or yesterday. This loop accepted a
    // one-day gap at every step, ended at a second same-day session, and read
    // `completed_at` (a UTC instant) as a UTC day.
    return currentWorkoutStreak(
        (data as List).map((log) => log['completed_at'] as String?));
  }

  Future<int> getTotalWorkoutCount() async {
    final uid = _uid;
    if (uid == null) return 0;
    // Counted past the first 1000 (C-APP-04).
    final data = await readAllRows(() => _supabase
        .from('workout_logs')
        .select('id')
        .eq('user_id', uid)
        .order('id', ascending: true));
    return data.length;
  }

  /// Completion rate over last 30 days: completed / (completed + abandoned).
  /// M18 · CL-3: null when there is nothing to rate (no ended session), not 0:
  /// "0%" reads as "quit everything" (as M17 WK-6 for the coach's view of the
  /// same figure). Signed out is still 0 (A-G6: an answer, not a failure).
  Future<double?> getCompletionRate() async {
    final uid = _uid;
    if (uid == null) return 0;
    // A UTC instant: a zoneless string is read as UTC, which moved the 30-day
    // window by the member's offset from UTC.
    final cutoff =
        DateTime.now().subtract(const Duration(days: 30)).toUtc().toIso8601String();
    final rows = await _supabase
        .from('workout_sessions')
        .select('status')
        .eq('user_id', uid)
        .gte('started_at', cutoff)
        .inFilter('status', ['completed', 'abandoned']);
    final all = (rows as List);
    if (all.isEmpty) return null;
    final completed = all.where((r) => r['status'] == 'completed').length;
    return completed / all.length;
  }

  /// Program adherence: workouts done this week / target days per week
  Future<double> getProgramAdherence({int targetDaysPerWeek = 4}) async {
    final count = await getWeeklyWorkoutCount();
    return (count / targetDaysPerWeek).clamp(0.0, 1.0);
  }

  Future<List<Map<String, dynamic>>> getPersonalRecords() async {
    final uid = _uid;
    if (uid == null) return [];
    try {
      // Every confirmed set, not an arbitrary first 1000 (C-APP-04); one
      // record per exercise by its library key where it has one (227).
      // `id`: see getTotalVolumeLifted (M24 · M23-NF-05).
      final rows = await _readWithKey('id, exercise_name, weight_kg, reps', (c) => _supabase
          .from('workout_set_logs')
          .select(c)
          .eq('user_id', uid)
          .eq('completed', true)
          .gt('weight_kg', 0)
          .order('id', ascending: true));
      return personalRecordsByIdentity(rows);
    } catch (e, st) {
      reportError('WorkoutService.getPersonalRecords', e, st);
      rethrow;
    }
  }

  Future<double> getTotalVolumeLifted() async {
    final uid = _uid;
    if (uid == null) return 0;
    // M24 · M23-NF-05: `id` is selected so that readAllRows can see a server
    // answering the next page with the same full page again (a proxy dropping
    // `offset`) and stop, rather than asking without end: its check compares
    // the `id`s at a page's ends, and only when the rows carry them. Nothing
    // here reads it.
    final data = await readAllRows(() => _supabase
        .from('workout_set_logs')
        .select('id, weight_kg, reps')
        .eq('user_id', uid)
        .eq('completed', true)
        .order('id', ascending: true));
    double total = 0;
    for (final row in data) {
      // M24 · M23-NF-04: as getExerciseProgression.
      total += (finiteNumberOrNull(
                  row['weight_kg'], 'workout_set_logs.weight_kg ${row['id']}') ??
              0) *
          ((row['reps'] as int?) ?? 0);
    }
    return total;
  }

  // ── Coach: client stats ───────────────────────────────────────────────────

  // F-15: the error propagates. `catch (_) { return []; }` made the screen's
  // "Error loading stats" arm unreachable, so a failed read was drawn as "No
  // Active Clients" — on the screen "Needs you today" opens for an at-risk
  // client.
  Future<List<Map<String, dynamic>>> getClientWorkoutStats(String coachId) async {
    final rows = await _supabase
        .from('coach_client_workout_stats')
        .select()
        .eq('coach_id', coachId);
    return List<Map<String, dynamic>>.from(rows as List);
  }

  Future<List<Map<String, dynamic>>> getClientPersonalRecords(String clientId) async {
    try {
      // `id`: see getTotalVolumeLifted (M24 · M23-NF-05).
      final rows = await _readWithKey('id, exercise_name, weight_kg, reps', (c) => _supabase
          .from('workout_set_logs')
          .select(c)
          .eq('user_id', clientId)
          .eq('completed', true)
          .gt('weight_kg', 0)
          .order('id', ascending: true));
      return personalRecordsByIdentity(rows);
    } catch (e, st) {
      reportError('WorkoutService.getClientPersonalRecords', e, st);
      rethrow;
    }
  }

  Future<List<Map<String, dynamic>>> getClientRecentSessions(String clientId, {int limit = 10}) async {
    try {
      final data = await _supabase
          .from('workout_sessions')
          .select()
          .eq('user_id', clientId)
          .eq('status', 'completed')
          .order('completed_at', ascending: false)
          .limit(limit);
      return List<Map<String, dynamic>>.from(data as List);
    } catch (e, st) {
      reportError('WorkoutService.getClientRecentSessions', e, st);
      rethrow;
    }
  }
}
