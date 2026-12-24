import 'dart:typed_data';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/observability/write_refused.dart';
import '../../../core/utils/photo_file_type.dart'
    show isPlainExt, photoMimeKeepingPlain;
import '../../../core/utils/read_all_rows.dart';
import '../../../core/utils/storage_path_segment.dart' show isUrlStableSegment;
import 'models/exercise_detail_model.dart';
import '../../workout/data/models/video_variant_model.dart';
import '../../workout/domain/exercise_identity.dart' show isLibraryId;
import '../domain/exercise_media_ref.dart';

class CustomExerciseService {
  // Resolved on use, not in the constructor — the same rule WorkoutService
  // states for itself. An eager field meant merely CONSTRUCTING this service
  // required an initialised Supabase instance, which put every screen that
  // holds one out of reach of widget tests.
  SupabaseClient get _db => Supabase.instance.client;

  String? get _uid => _db.auth.currentUser?.id;

  /// Last error from a create/upload, surfaced to the UI for diagnostics.
  Object? lastError;

  /// P0-FL-59d · the last failure this service recorded itself, so a caller
  /// that records what is left in [lastError] does not record it a second time.
  Object? recordedError;

  /// Leaves [e] in [lastError] and records it, once.
  void _failed(String origin, Object e,
      [StackTrace? st, Map<String, Object?>? context]) {
    lastError = recordedError = e;
    reportError('CustomExerciseService.$origin', e, st, context);
  }

  /// M24 · X2b (REVIEW_I4_X2 F1) · the recording the last [setCoachVoice] is
  /// KNOWN not to have written: no row answered, nothing was sent, or the
  /// database refused it ([writeRefused]). Null after any other outcome --
  /// a write whose answer never came, or came as a failure that says nothing
  /// about the write, may have stored it.
  String? _voiceKnownUnsaved;

  /// P0-FL-59d · true when [owner] is no longer the signed-in account: that is
  /// recorded and the caller sends nothing.
  bool _accountChanged(String origin, String owner) {
    if (_uid == owner) return false;
    _failed(origin, StateError('$origin: the signed-in account changed'));
    return true;
  }

  /// "Barbell Squat" -> "barbell-squat".
  static String slugify(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');

  // ── Fetch ─────────────────────────────────────────────────────────────────

  Future<List<ExerciseDetail>> getMyExercises() async {
    final uid = _uid;
    if (uid == null) return [];
    try {
      final rows = await _db
          .from('custom_exercises')
          .select()
          .eq('coach_id', uid)
          .order('created_at', ascending: false);
      return (rows as List).map((r) => ExerciseDetail.fromJson(r)).toList();
    } on PostgrestException {
      // A failed read is not "no exercises" (error contract): it surfaces, and
      // the screens say so rather than showing a library missing them.
      rethrow;
    }
  }

  /// An `ilike` pattern that matches [name] itself, case-insensitively, and
  /// nothing else: LIKE's wildcards in the name are escaped.
  ///
  /// C-APP-09 · these lookups matched `%name%` and took whichever row came
  /// first, unordered: "Squat" is part of 40 library names and "Plank" of
  /// several, so the workout guide could play another movement's form video
  /// (Front Squat's for "Squat") and the set tracker took another exercise's
  /// tracking flags (Side Plank's for "Plank"). A name with no exact entry now
  /// gets the defaults / the guide's next video source instead.
  static String exactNamePattern(String name) =>
      name.trim().replaceAllMapped(RegExp(r'[\\%_]'), (m) => '\\${m[0]}');

  /// Tracking flags for the exercise named [name] in the global library.
  /// Defaults to supporting both when there's no matching record.
  ///
  /// OD-34 / 227: when the prescription carries the library row's id
  /// ([libraryExerciseId], a uuid -- prescriptions get one from migration 227)
  /// the flags are read from THAT row, whatever the name says; the name is the
  /// fallback for an id that is not a library row the member can read.
  Future<({bool rpe, bool pr})> metaForName(String name,
      {String? libraryExerciseId}) async {
    final n = name.trim();
    final id = libraryExerciseId?.trim();
    if (id != null && isLibraryId(id)) {
      try {
        final rows = await _db
            .from('custom_exercises')
            .select('supports_rpe_tracking, supports_pr_tracking')
            .eq('id', id)
            .limit(1);
        if ((rows as List).isNotEmpty) {
          final r = rows.first as Map;
          return (
            rpe: r['supports_rpe_tracking'] != false,
            pr: r['supports_pr_tracking'] != false,
          );
        }
      } catch (e, st) {
        reportError('CustomExerciseService.metaForName', e, st);
      }
    }
    if (n.isEmpty) return (rpe: true, pr: true);
    try {
      final rows = await _db
          .from('custom_exercises')
          .select('supports_rpe_tracking, supports_pr_tracking')
          .eq('visibility', 'global')
          .eq('submission_status', 'approved')
          .ilike('name', exactNamePattern(n))
          .limit(1);
      if ((rows as List).isNotEmpty) {
        final r = rows.first as Map;
        return (
          rpe: r['supports_rpe_tracking'] != false,
          pr: r['supports_pr_tracking'] != false,
        );
      }
    } catch (e, st) {
      // P0-FL-50a · best-effort enrichment: the set tracker keeps its safe
      // default (show RPE/PR) — but a failed read is RECORDED, not silently
      // the same as "this exercise has no library record". Nothing is cached.
      reportError('CustomExerciseService.metaForName', e, st);
    }
    return (rpe: true, pr: true);
  }

  /// First video URL for the exercise named [name] in the global library
  /// (coach/admin uploaded), or null. Used by the in-workout Exercise Guide.
  /// Exact name only (C-APP-09, [exactNamePattern]).
  Future<String?> findVideoForName(String name) async {
    final n = name.trim();
    if (n.isEmpty) return null;
    try {
      final rows = await _db
          .from('custom_exercises')
          .select('name, video_variants')
          .eq('visibility', 'global')
          .eq('submission_status', 'approved')
          .ilike('name', exactNamePattern(n))
          .limit(5);
      for (final r in (rows as List)) {
        final vv = r['video_variants'];
        if (vv is List && vv.isNotEmpty && vv.first is Map) {
          final url = (vv.first as Map)['url'] as String?;
          if (url != null && url.trim().isNotEmpty) return url.trim();
        }
      }
    } catch (e, st) {
      // P0-FL-50a · best-effort: the guide falls back to the next video
      // source (and finally "Watch form video"), but the failure is recorded.
      reportError('CustomExerciseService.findVideoForName', e, st);
    }
    return null;
  }

  Future<List<ExerciseDetail>> getGlobalApprovedExercises() async {
    try {
      final rows = await _db
          .from('custom_exercises')
          .select()
          .eq('visibility', 'global')
          .eq('submission_status', 'approved')
          // A to Z, stated: postgrest-dart orders DESCENDING when `ascending`
          // is omitted, which listed the published exercises Z to A.
          .order('name', ascending: true);
      return (rows as List).map((r) => ExerciseDetail.fromJson(r)).toList();
    } on PostgrestException {
      rethrow; // a failed read is not "no published exercises"
    }
  }

  // ── Create ────────────────────────────────────────────────────────────────

  Future<String?> createExercise({
    required String name,
    required String category,
    required String muscleGroup,
    required List<String> secondaryMuscles,
    required String equipment,
    required String difficulty,
    required String description,
    required List<String> instructions,
    required List<String> coachingCues,
    required List<String> commonMistakes,
    required List<String> alternatives,
    String? beginnerModification,
    String? advancedProgression,
    required List<String> tags,
    required List<VideoVariant> videoVariants,
    String? imageUrl,
    String visibility = 'private',
    Map<String, dynamic>? extra, // additional columns (metadata)
  }) async {
    // S3: cleared before the signed-out return, so a caller never reads an
    // earlier call's error as this one's.
    lastError = null;
    final uid = _uid;
    if (uid == null) return null;
    final data = <String, dynamic>{
      'coach_id': uid,
      'name': name,
      'category': category,
      'muscle_group': muscleGroup,
      'secondary_muscles': secondaryMuscles,
      'equipment': equipment,
      'difficulty': difficulty,
      'description': description,
      'instructions': instructions,
      'coaching_cues': coachingCues,
      'common_mistakes': commonMistakes,
      'alternatives': alternatives,
      if (beginnerModification != null) 'beginner_modification': beginnerModification,
      if (advancedProgression != null) 'advanced_progression': advancedProgression,
      'tags': tags,
      'video_variants': videoVariants.map((v) => v.toJson()).toList(),
      if (imageUrl != null) 'image_url': imageUrl,
      'visibility': visibility,
      ...?extra,
    };
    // Coach-published global exercises go live for clients immediately.
    if (visibility == 'global') data['submission_status'] = 'approved';
    // Always have a slug (derive from name) so every exercise is enrichable and
    // re-saving the same name updates rather than duplicates.
    data['slug'] ??= slugify(name);
    final slug = data['slug'] as String?;
    try {
      // Upsert by (coach_id, slug): re-importing the same exercise updates the
      // existing row instead of creating a duplicate.
      if (slug != null) {
        final existing = await _db
            .from('custom_exercises')
            .select('id')
            .eq('coach_id', uid)
            .eq('slug', slug)
            .maybeSingle();
        // P0-FL-59d · the row is written as the coach who saved it, or not.
        if (_accountChanged('createExercise', uid)) return null;
        if (existing != null) {
          final eid = existing['id'] as String;
          // P0-FL-57a · .select() so an RLS-filtered update (0 rows, no error)
          // is not returned as a save.
          final res = await _db
              .from('custom_exercises')
              .update(data)
              .eq('id', eid)
              .select('id');
          if ((res as List).isEmpty) {
            _failed('createExercise', "You don't have permission to edit this exercise");
            return null;
          }
          return eid;
        }
      }
      final row = await _db.from('custom_exercises').insert(data).select().single();
      return row['id'] as String;
    } catch (e, st) {
      _failed('createExercise', e, st);
      return null;
    }
  }

  /// Fan a master-schema exercise JSON out into the normalized child tables
  /// (exercise_muscles/equipment/tags/media/substitutions/progressions/
  /// modifications/analytics). Idempotent server-side. Safe to call after
  /// createExercise; failures don't block the core save.
  Future<bool> syncRelations(String exerciseId, Map<String, dynamic> masterJson) async {
    try {
      await _db.rpc('sync_exercise_relations', params: {
        'p_exercise_id': exerciseId,
        'p': masterJson,
      });
      return true;
    } catch (e) { lastError = e; return false; }
  }

  /// Ask the enrich-exercise edge function to generate + save coaching content
  /// (instructions, cues, mistakes, breathing, AI tips) for [slug].
  ///
  /// P0-FL-57a · `error` is what `couldntMessage` classifies: the failure
  /// itself when the request never reached the server, otherwise a fixed
  /// 'Enrichment failed'. It was the function's own text (or the exception
  /// stringified). What went wrong is recorded here, and in [lastError].
  Future<({bool ok, Object? error})> enrichWithAI(String slug) async {
    lastError = null; // never report an earlier call's error
    const refused = 'Enrichment failed';
    try {
      final res = await _db.functions.invoke('enrich-exercise', body: {'slug': slug});
      if (res.status == 200) return (ok: true, error: null);
      lastError = FunctionException(status: res.status, details: res.data);
      reportError('CustomExerciseService.enrichWithAI', lastError!);
      return (ok: false, error: refused);
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.enrichWithAI', e, st);
      return (ok: false, error: isNetworkFailure(e) ? e : refused);
    }
  }

  /// Coach/admin: attach media (image + videos) to any exercise, without
  /// touching the admin-managed text content. Privileged via the RPC.
  Future<bool> updateExerciseMedia(String id,
      {String? imageUrl, required List<Map<String, dynamic>> videoVariants}) async {
    lastError = null; // never report an earlier call's error
    try {
      final res = await _db.rpc('update_exercise_media', params: {
        'p_id': id,
        'p_image_url': imageUrl,
        'p_video_variants': videoVariants,
      });
      // P0-FL-7 · the RPC returns `found` (migration 072): false = no row was
      // updated. That was discarded and the media counted as saved.
      if (res == false) {
        lastError = 'No exercise was updated';
        return false;
      }
      return true;
    } catch (e) { lastError = e; return false; }
  }

  /// Substitute exercises for a given exercise — same muscle group from the
  /// global library, excluding the exercise itself. For the active-workout swap.
  Future<List<Map<String, dynamic>>> getSubstitutes(String name, String muscleGroup) async {
    final mg = muscleGroup.trim();
    // Never recommend across muscle groups — an unknown group returns nothing
    // rather than a random grab of any approved exercise.
    if (mg.isEmpty) return [];
    try {
      final rows = await _db.from('custom_exercises')
          .select('name, muscle_group, equipment, difficulty')
          .eq('visibility', 'global').eq('submission_status', 'approved')
          .ilike('muscle_group', '%$mg%')
          .neq('name', name).limit(12);
      return List<Map<String, dynamic>>.from(rows as List);
    } catch (e, st) {
      // P0-FL-50a · a failed read is not "no substitutes": recorded, and the
      // swap sheet says it couldn't load them (with a retry).
      reportError('CustomExerciseService.getSubstitutes', e, st);
      rethrow;
    }
  }

  /// A YouTube id resolved by the bulk video-enrichment pipeline, keyed by
  /// exercise name — covers the hardcoded library too (which isn't in the DB).
  Future<String?> findEnrichedVideo(String name) async {
    final key = name.trim().toLowerCase();
    if (key.isEmpty) return null;
    try {
      final row = await _db
          .from('exercise_videos')
          .select('youtube_id')
          .eq('name_key', key)
          .maybeSingle();
      final id = row?['youtube_id'] as String?;
      return (id != null && id.trim().isNotEmpty) ? id : null;
    } catch (e, st) {
      // P0-FL-50a · best-effort (the curated guide id / external link remains),
      // but recorded rather than read as "no enriched video".
      reportError('CustomExerciseService.findEnrichedVideo', e, st);
      return null;
    }
  }

  /// Coach/admin: run the YouTube video enrichment for a batch of exercise names
  /// (the edge function resolves real embeddable ids and caches them). Returns
  /// the number updated, or null on failure.
  Future<int?> enrichExerciseVideos(List<String> names, {bool force = false}) async {
    try {
      final res = await _db.functions.invoke('enrich-exercise-videos',
          body: {'names': names, 'force': force});
      final data = res.data;
      if (data is Map && data['updated'] is int) return data['updated'] as int;
      return 0;
    } catch (e, st) { _failed('enrichExerciseVideos', e, st); return null; } // M24 · M23-EX-YT
  }

  /// Bulk AI content enrichment for the GLOBAL `exercises` table (instructions,
  /// cues, mistakes, beginner/advanced variants, alternatives). Processes one
  /// batch and returns {updated, failed, remaining} so a caller can loop until
  /// remaining hits 0. null = the call failed (see [lastError]).
  Future<({int updated, int failed, int remaining})?> enrichExerciseContent(
      {int limit = 15, bool force = false}) async {
    try {
      final res = await _db.functions.invoke('enrich-exercise-content',
          body: {'limit': limit, 'force': force});
      final d = res.data;
      if (d is Map) {
        return (
          updated: (d['updated'] as int?) ?? 0,
          failed: (d['failed'] as int?) ?? 0,
          remaining: (d['remaining_stubs'] as int?) ?? 0,
        );
      }
      return (updated: 0, failed: 0, remaining: 0);
    } catch (e) { lastError = e; return null; }
  }

  /// Live content-completion metrics across the global `exercises` library.
  /// Returns per-field filled counts + total, for the Content Management Center.
  Future<({int total, Map<String, int> filled})> exerciseContentStats() async {
    const fields = [
      'image_url', 'instructions', 'coaching_cues', 'common_mistakes',
      'beginner_modification', 'advanced_progression', 'alternatives',
    ];
    bool has(dynamic v) {
      if (v == null) return false;
      if (v is String) return v.trim().isNotEmpty;
      if (v is List) return v.isNotEmpty;
      if (v is Map) return v.isNotEmpty;
      return true;
    }
    // M25 · PS-I4-13: every exercise, a page at a time. One read stopped at
    // PostgREST's 1000 rows without an error, and the total and each field's
    // count were then of an arbitrary 1000. `id` is selected and ordered last,
    // as readAllRows needs.
    final list = await readAllRows(() => _db
        .from('exercises')
        .select('id,${fields.join(',')},'
            'video_variants,video_assets,muscle_group,equipment')
        .order('id', ascending: true));
    final filled = <String, int>{for (final f in fields) f: 0};
    filled['video'] = 0;
    filled['ai_ready'] = 0;
    for (final r in list) {
      for (final f in fields) { if (has(r[f])) filled[f] = filled[f]! + 1; }
      if (has(r['video_variants']) || has(r['video_assets'])) filled['video'] = filled['video']! + 1;
      if (has(r['instructions']) && has(r['coaching_cues']) &&
          has(r['muscle_group']) && has(r['equipment'])) {
        filled['ai_ready'] = filled['ai_ready']! + 1;
      }
    }
    return (total: list.length, filled: filled);
  }

  /// Content-pipeline lifecycle counts (draft/ai_generated/under_review/…).
  /// Returns null if migration 083 isn't applied yet (RPC absent).
  Future<Map<String, dynamic>?> contentPipelineStats() async {
    try {
      final res = await _db.rpc('exercise_content_stats');
      if (res is List && res.isNotEmpty) return (res.first as Map).cast<String, dynamic>();
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// M19 · AW-12: PostgREST or Postgres saying a column, table or function
  /// is not there (42703, 42P01, 42883; PGRST204, PGRST205, PGRST202) — the
  /// one failure of a pipeline read that means "not migrated".
  static bool schemaAbsent(Object? e) =>
      e is PostgrestException &&
      const {'42703', '42P01', '42883', 'PGRST202', 'PGRST204', 'PGRST205'}
          .contains(e.code);

  /// Exercises awaiting an editor (AI drafts + revisions), newest AI first.
  /// Returns null if the pipeline columns don't exist yet (migration 083) —
  /// and, M19 · AW-12, for any other failure, which is recorded; [lastError]
  /// tells them apart ([schemaAbsent]). It was null for any failure, read as
  /// "not migrated".
  Future<List<Map<String, dynamic>>?> reviewQueue({int limit = 50}) async {
    lastError = null;
    try {
      final rows = await _db.from('exercises').select(
              'id,name,muscle_group,equipment,difficulty,instructions,coaching_cues,'
              'common_mistakes,beginner_modification,advanced_progression,alternatives,'
              'ai_confidence,content_status,content_version')
          .inFilter('content_status', ['ai_generated', 'under_review', 'needs_revision'])
          .order('ai_confidence', ascending: true)
          .limit(limit);
      return (rows as List).cast<Map<String, dynamic>>();
    } catch (e, st) {
      if (schemaAbsent(e)) { lastError = e; return null; }
      _failed('reviewQueue', e, st);
      return null;
    }
  }

  /// Move an exercise through the editorial lifecycle (approve/publish/revise…).
  Future<bool> reviewExercise(String id, String status) async {
    lastError = null; // S3: never report an earlier call's error
    try {
      await _db.rpc('review_exercise_content', params: {'p_id': id, 'p_status': status});
      return true;
    } catch (e, st) { _failed('reviewExercise', e, st); return false; } // M23 · H-10
  }

  /// Library-wide certification counts (how many exercises each module can
  /// safely consume). Null if migration 084 isn't applied.
  Future<Map<String, dynamic>?> certificationSummary() async {
    try {
      final res = await _db.rpc('certification_summary');
      if (res is List && res.isNotEmpty) return (res.first as Map).cast<String, dynamic>();
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// The certification object for ONE exercise — the single source of truth a
  /// module uses to decide "can I use this?". Null if 084 absent.
  Future<Map<String, dynamic>?> exerciseCertification(String id) async {
    try {
      final res = await _db.rpc('exercise_certification', params: {'p_id': id});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  // ── Movement Intelligence Engine (graph) ──────────────────────────────────
  /// Everything the graph knows about one exercise (relationships + neighbors).
  /// Null if migration 085 isn't applied.
  Future<Map<String, dynamic>?> movementGraph(String exerciseId) async {
    try {
      final res = await _db.rpc('movement_graph', params: {'p_exercise_id': exerciseId});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// Graph shape overview (node/edge counts by type). Null if 085 absent.
  Future<Map<String, dynamic>?> movementGraphStats() async {
    try {
      final res = await _db.rpc('movement_graph_stats');
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// (Re)derive the graph from existing exercise columns. Admin/content-manager.
  /// Returns {nodes, edges} or null on failure.
  Future<Map<String, dynamic>?> rebuildMovementGraph() async {
    try {
      final res = await _db.rpc('rebuild_movement_graph');
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  // ── MIE Phase 2: Programming Intelligence ─────────────────────────────────
  /// Intelligence-layer coverage (how many exercises have a profile). Null if 087 absent.
  Future<Map<String, dynamic>?> intelligenceStats() async {
    try {
      final res = await _db.rpc('intelligence_stats');
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// Derive partial intelligence profiles from existing exercise data. Admin.
  Future<Map<String, dynamic>?> rebuildExerciseIntelligence() async {
    try {
      final res = await _db.rpc('rebuild_exercise_intelligence');
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// AI-enrich full intelligence profiles (Phase 2b). One batch; loop until
  /// remaining hits 0. Profiles land as 'ai_generated' for human review.
  Future<({int updated, int failed, int remaining})?> enrichExerciseIntelligence(
      {int limit = 10}) async {
    try {
      final res = await _db.functions.invoke('enrich-exercise-intelligence',
          body: {'limit': limit});
      final d = res.data;
      if (d is Map) {
        return (
          updated: (d['updated'] as int?) ?? 0,
          failed: (d['failed'] as int?) ?? 0,
          remaining: (d['remaining_drafts'] as int?) ?? 0,
        );
      }
      return (updated: 0, failed: 0, remaining: 0);
    } catch (e) { lastError = e; return null; }
  }

  // ── Per-attribute knowledge review ────────────────────────────────────────
  /// Profiles awaiting attribute-level review (lowest confidence first). Null if 091 absent
  /// — and, M19 · AW-12, for any other failure (recorded), as [reviewQueue].
  Future<List<Map<String, dynamic>>?> intelligenceReviewQueue({int limit = 50}) async {
    lastError = null;
    try {
      final res = await _db.rpc('intelligence_review_queue', params: {'p_limit': limit});
      if (res is List) return res.cast<Map<String, dynamic>>();
      throw StateError('intelligence_review_queue answered ${res.runtimeType}, '
          'not a list');
    } catch (e, st) {
      if (schemaAbsent(e)) { lastError = e; return null; }
      _failed('intelligenceReviewQueue', e, st);
      return null;
    }
  }

  /// Merged per-attribute state (confidence + review status) for one profile.
  Future<Map<String, dynamic>?> attributeReviewState(String exerciseId) async {
    try {
      final res = await _db.rpc('attribute_review_state', params: {'p_exercise_id': exerciseId});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// Approve / reject / flag-for-edit a single attribute.
  Future<bool> reviewAttribute(String exerciseId, String attribute, String status,
      {String? note}) async {
    try {
      await _db.rpc('review_attribute', params: {
        'p_exercise_id': exerciseId, 'p_attribute': attribute, 'p_status': status,
        if (note != null) 'p_note': note,
      });
      return true;
    } catch (e, st) { _failed('reviewAttribute', e, st); return false; } // M23 · H-10
  }

  /// Finalize a profile — derives status from its attribute reviews. Returns new status.
  Future<String?> finalizeIntelligence(String exerciseId) async {
    try {
      final res = await _db.rpc('finalize_intelligence', params: {'p_exercise_id': exerciseId});
      return res?.toString();
    } catch (e) { lastError = e; return null; }
  }

  /// Move an intelligence profile through the review lifecycle.
  Future<bool> reviewIntelligence(String id, String status) async {
    try {
      await _db.rpc('review_intelligence', params: {'p_id': id, 'p_status': status});
      return true;
    } catch (e, st) { _failed('reviewIntelligence', e, st); return false; } // M23 · H-10
  }

  /// Deterministic MIE decision: rank exercises for a programming context, best
  /// first. context: {goal, equipment[], recovery, experience, injuries[],
  /// recent_patterns[]}. The engine decides; an LLM only explains later.
  Future<List<Map<String, dynamic>>?> rankExercises(
      Map<String, dynamic> context, {int limit = 10}) async {
    try {
      final res = await _db.rpc('rank_exercises',
          params: {'p_context': context, 'p_limit': limit});
      if (res is List) return res.cast<Map<String, dynamic>>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  // ── MIE Phase 3: Rules Engine + Warm-Up Generator ─────────────────────────
  /// Build one rule-constrained, scored workout for a context. Deterministic —
  /// the engine decides. Returns {selected, warmup, volume_factor, rules_applied}.
  Future<Map<String, dynamic>?> buildWorkout(Map<String, dynamic> context) async {
    try {
      final res = await _db.rpc('build_workout', params: {'p_context': context});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// Validate a week plan (list of days, each a list of exercise ids) against the
  /// cross-day rules. Returns {violations, spinal_days, ok}.
  Future<Map<String, dynamic>?> validateWeek(List<List<String>> days) async {
    try {
      final res = await _db.rpc('validate_week', params: {'p_days': days});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// Seed the curated mobility/activation warm-up library into the graph. Admin.
  Future<Map<String, dynamic>?> seedWarmupLibrary() async {
    try {
      final res = await _db.rpc('seed_warmup_library');
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  // ── MIE Phase 4: Decision Intelligence ────────────────────────────────────
  /// Build AND record a workout: returns the plan + decision `trace` + trace_id.
  /// The trace is structured data (coach/client/debugger read it, no AI).
  Future<Map<String, dynamic>?> generateWorkout(Map<String, dynamic> context,
      {String? subjectId}) async {
    try {
      final res = await _db.rpc('generate_workout', params: {
        'p_context': context,
        if (subjectId != null) 'p_subject': subjectId,
      });
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// L4: narrate a recorded decision trace into coach/client language. The LLM
  /// is constrained to the trace only (never invents). Returns the explanation.
  Future<String?> explainDecision(String traceId, {String audience = 'client'}) async {
    try {
      final res = await _db.functions.invoke('explain-decision',
          body: {'trace_id': traceId, 'audience': audience});
      final d = res.data;
      if (d is Map && d['explanation'] is String) return d['explanation'] as String;
      return null;
    } catch (e) { lastError = e; return null; }
  }

  /// Coaching-quality observability — a KPI bundle composed from EXISTING data
  /// and analytics RPCs (no new backend). Every piece degrades independently.
  ///
  /// P0-FL-50a · a count that FAILED was returned as 0 — an admin KPI showing
  /// zero was a false fact. A failed count/average is now recorded, left null,
  /// and its key listed under [observabilityFailedKey] so the screen shows it
  /// as unknown, never 0 (and an average's "no data" stays distinguishable
  /// from "couldn't load").
  Future<Map<String, dynamic>> platformObservability() async {
    final failed = <String>[];
    Object? firstError;
    Future<int?> cnt(String key, String table, [Map<String, String> eq = const {}]) async {
      try {
        // M23 · H-06: the exact count from the server (Content-Range), as
        // qa_suites.dart; the length of a capped list could never exceed
        // one response's rows.
        var q = _db.from(table).count(CountOption.exact);
        eq.forEach((k, v) => q = q.eq(k, v));
        return await q;
      } catch (e, st) {
        reportError('CustomExerciseService.platformObservability.$key', e, st);
        failed.add(key);
        firstError ??= e;
        return null;
      }
    }
    Future<int?> avgOf(String key, String table, String col) async {
      try {
        final r = await _db.from(table).select(col).limit(5000);
        final v = (r as List).map((e) => e[col]).whereType<num>().toList();
        return v.isEmpty ? null : (v.reduce((a, b) => a + b) / v.length).round();
      } catch (e, st) {
        reportError('CustomExerciseService.platformObservability.$key', e, st);
        failed.add(key);
        firstError ??= e;
        return null;
      }
    }
    final out = <String, dynamic>{};
    out['programs_generated']  = await cnt('programs_generated', 'workout_programs', {'engine_generated': 'true'});
    out['decision_traces']     = await cnt('decision_traces', 'decision_traces');
    out['predictions']         = await cnt('predictions', 'predictions');
    out['weekly_reviews_sent'] = await cnt('weekly_reviews_sent', 'communications', {'type': 'weekly_review', 'status': 'sent'});
    out['communications_total']= await cnt('communications_total', 'communications');
    out['avg_adherence']       = await avgOf('avg_adherence', 'weekly_feedback', 'completion_pct');
    out['avg_goal_confidence'] = await avgOf('avg_goal_confidence', 'predictions', 'confidence');
    out['analytics']           = await decisionAnalytics();
    // M18 · AW-12: these two answer null both when the RPC answers nothing
    // and when the read FAILED (recorded in lastError). A failure is listed
    // in `failed`, like the counts above, so it is said and not drawn as 0.
    // M19 · FL-8: an absent migration means the RPC does not exist, which
    // throws; it was counted as a failure too ("Couldn't load 2 figures" on a
    // database without 084/087). The error code now tells the two apart
    // ([schemaAbsent], M19 AW-12): an absent function is unknown, not failed.
    Future<Map<String, dynamic>?> summary(
        String key, Future<Map<String, dynamic>?> Function() read) async {
      lastError = null;
      final v = await read();
      final e = lastError;
      if (v == null && e != null && !schemaAbsent(e)) {
        reportError('CustomExerciseService.platformObservability.$key', e,
            StackTrace.current);
        failed.add(key);
        firstError ??= e;
      }
      return v;
    }
    out['certification']       = await summary('certification', certificationSummary);
    out['intelligence']        = await summary('intelligence', intelligenceStats);
    out[observabilityFailedKey] = failed;
    out[observabilityErrorKey] = firstError;
    return out;
  }

  /// Key in [platformObservability]'s result listing the figures that could
  /// not be read (a `List<String>` of their keys).
  static const observabilityFailedKey = 'failed';

  /// Key holding the first such failure (to word the notice; never shown).
  static const observabilityErrorKey = 'failed_error';

  /// Aggregate decision analytics across recorded traces. Null if 089 absent.
  Future<Map<String, dynamic>?> decisionAnalytics() async {
    try {
      final res = await _db.rpc('decision_analytics');
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e) { lastError = e; return null; }
  }

  // ── Layered exercise media (coach overlay) ────────────────────────────────
  /// Resolve the highest-priority coaching overlay for the current viewer
  /// (client → coach → official). Null/`has_coach_overlay:false` if none.
  ///
  /// P0-FL-53a · a FAILED read throws (after being recorded): it returned
  /// null, which is also "no overlay", so a client was silently shown no
  /// coaching.
  Future<Map<String, dynamic>?> resolveExerciseMedia(String exerciseId) async {
    try {
      final uid = _db.auth.currentUser?.id;
      final res = await _db.rpc('resolve_exercise_media',
          params: {'p_exercise_id': exerciseId, 'p_viewer_id': uid});
      if (res is Map) return res.cast<String, dynamic>();
      return null;
    } catch (e, st) {
      reportError('CustomExerciseService.resolveExerciseMedia', e, st);
      rethrow;
    }
  }

  /// The current coach's own overlay for an exercise (for editing). Null if none.
  ///
  /// P0-FL-53a · a FAILED read throws (after being recorded): it returned
  /// null, so Coach Focus offered "Add your coaching" — and saving that blank
  /// editor overwrote the coach's existing overlay.
  Future<Map<String, dynamic>?> getCoachOverlay(String exerciseId) async {
    try {
      final uid = _db.auth.currentUser?.id;
      final r = await _db.from('coach_exercise_media').select()
          .eq('coach_id', uid ?? '').eq('exercise_id', exerciseId).maybeSingle();
      return r?.cast<String, dynamic>();
    } catch (e, st) {
      reportError('CustomExerciseService.getCoachOverlay', e, st);
      rethrow;
    }
  }

  /// Create/replace the coach's overlay (a partial override — any field optional).
  ///
  /// P0-FL-53a · false (with [lastError] set and the failure recorded) when
  /// the upsert failed or wrote no row (an RLS-filtered update returns no
  /// error and no row). It caught the error without recording it, and the
  /// sheet closed as if the coaching were saved.
  ///
  /// P0-FL-59d · [expectedUid] is the coach whose sheet this was typed in: for
  /// anyone else nothing is sent (their own overlay would be replaced).
  Future<bool> upsertCoachOverlay(String exerciseId,
      {String? note, List<String>? focus, String? videoRef, String? expectedUid}) async {
    lastError = null; // never report an earlier call's error
    try {
      final uid = _db.auth.currentUser?.id;
      if (expectedUid != null && _accountChanged('upsertCoachOverlay', expectedUid)) {
        return false;
      }
      if (uid == null) {
        lastError = 'No coaching was saved';
        reportError('CustomExerciseService.upsertCoachOverlay', lastError!);
        return false;
      }
      final res = await _db.from('coach_exercise_media').upsert({
        'coach_id': uid, 'exercise_id': exerciseId,
        'note': note, 'focus': focus ?? [], 'video_ref': videoRef,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, onConflict: 'coach_id,exercise_id').select('exercise_id'); // no id column (PK coach_id, exercise_id)
      if ((res as List).isEmpty) {
        lastError = 'No coaching was saved';
        reportError('CustomExerciseService.upsertCoachOverlay', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.upsertCoachOverlay', e, st);
      return false;
    }
  }

  // ── Coaching packs (reusable cue sets) ────────────────────────────────────
  /// The current coach's saved cue packs (name + cues), newest first.
  Future<List<Map<String, dynamic>>> getCoachingPacks() async {
    try {
      final uid = _db.auth.currentUser?.id;
      final r = await _db.from('coach_coaching_packs').select()
          .eq('coach_id', uid ?? '').order('created_at', ascending: false);
      return (r as List).cast<Map<String, dynamic>>();
    } catch (e, st) {
      // P0-FL-50a · a failed read is not "no packs": recorded and rethrown,
      // so the editor says it couldn't load them (with a retry).
      reportError('CustomExerciseService.getCoachingPacks', e, st);
      rethrow;
    }
  }

  /// Save a named cue set for reuse across exercises.
  ///
  /// P0-FL-53a · false (with [lastError] set and the failure recorded) when
  /// the insert failed or returned no row; the caller ignored the result and
  /// carried on as if the pack were saved.
  ///
  /// P0-FL-59d · for anyone but [expectedUid] nothing is sent.
  Future<bool> createCoachingPack(String name, List<String> cues,
      {String? expectedUid}) async {
    lastError = null; // never report an earlier call's error
    try {
      final uid = _db.auth.currentUser?.id;
      if (expectedUid != null && _accountChanged('createCoachingPack', expectedUid)) {
        return false;
      }
      if (uid == null || name.trim().isEmpty) {
        lastError = 'No cue pack was saved';
        reportError('CustomExerciseService.createCoachingPack', lastError!);
        return false;
      }
      final res = await _db.from('coach_coaching_packs')
          .insert({'coach_id': uid, 'name': name.trim(), 'cues': cues})
          .select('id');
      if ((res as List).isEmpty) {
        lastError = 'No cue pack was saved';
        reportError('CustomExerciseService.createCoachingPack', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.createCoachingPack', e, st);
      return false;
    }
  }

  Future<bool> deleteCoachingPack(String id) async {
    lastError = null; // never report an earlier call's error
    try {
      // P0-FL-50a · .select('id') so an RLS-filtered delete (0 rows, no
      // error) is a failure, not "deleted".
      final res = await _db.from('coach_coaching_packs').delete().eq('id', id).select('id');
      if ((res as List).isEmpty) {
        lastError = 'No cue pack was deleted';
        reportError('CustomExerciseService.deleteCoachingPack', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.deleteCoachingPack', e, st);
      return false;
    }
  }

  // ── Coach audio (voice note on an exercise) ───────────────────────────────
  /// Upload recorded audio bytes to coach-media, return the **object path**.
  ///
  /// SEC-VOICE-2. This returned `getPublicUrl(path)`, and `setCoachVoice`
  /// persisted that into `coach_exercise_media.voice_url` — a permanent,
  /// unauthenticated URL to a recording of a coach's voice, on a bucket
  /// confirmed public by live probe. Render-time signing was added in the
  /// previous wave and the Dart prerequisite recorded DONE, but only the
  /// *display* half had been done: what was **stored** was still a public URL,
  /// so every existing row is a live unauthenticated link.
  ///
  /// The path is what is stored now, matching SEC-VIDEO-1's treatment of the
  /// sibling video path and this repository's own rule for protected media in
  /// `chat_media_path.dart`: *"The bucket is PRIVATE. Nothing in the app may
  /// call `getPublicUrl()` on it"*.
  ///
  /// Both readers normalise either form via `coachVoiceSigningPath`, so legacy
  /// rows keep working and no migration is required to land this.
  ///
  /// P0-FL-59d · for anyone but [expectedUid] nothing is sent.
  Future<String?> uploadCoachVoice(String exerciseId, Uint8List bytes,
      {String ext = 'm4a', String? expectedUid}) async {
    lastError = null; // never report an earlier call's error
    try {
      final uid = _db.auth.currentUser?.id;
      if (expectedUid != null && _accountChanged('uploadCoachVoice', expectedUid)) {
        return null;
      }
      if (uid == null) {
        _failed('uploadCoachVoice', 'No voice note was sent');
        return null;
      }
      final path = 'voice/$uid/$exerciseId-${DateTime.now().millisecondsSinceEpoch}.$ext';
      await _db.storage.from('coach-media').uploadBinary(path, bytes,
          fileOptions: const FileOptions(contentType: 'audio/mp4', upsert: true));
      return path;
    } catch (e, st) {
      _failed('uploadCoachVoice', e, st);
      return null;
    }
  }

  /// A short-lived URL for a stored coach voice note.
  ///
  /// SEC-VOICE-1 (prerequisite) / SEC-VOICE-2. `uploadCoachVoice` **used to**
  /// store a `getPublicUrl(...)` value, which is permanent and unauthenticated
  /// — rows written before SEC-VOICE-2 still hold one, which is why this
  /// resolver must keep accepting that form. The
  /// repository's own rule for protected media is the opposite — see
  /// `chat_media_path.dart`: *"The bucket is PRIVATE. Nothing in the app may
  /// call `getPublicUrl()` on it"*, with display going through
  /// `createSignedUrl()` at render time. `progress-photos` and `chat-media`
  /// already do exactly that with a 3600s expiry.
  ///
  /// Signing works on a public bucket too, so this lands safely **now** and is
  /// the change `docs/proposed/SEC_VOICE_1_coach_media_private.sql` says must
  /// accompany the migration — without it, privatising the bucket stops every
  /// existing voice note from loading.
  ///
  /// Accepts either a stored public URL (legacy rows) or a bare object path,
  /// because `coachVoiceObjectPath` normalises both. Returns `null` when the
  /// value is not a `coach-media` reference, so a foreign URL is never signed.
  /// Which object path, if any, a stored value may be signed for.
  ///
  /// Pure and separate so the negative cases can be asserted directly: a
  /// mutation that let ANY value through survived a source-level check,
  /// because the method's `catch` also contains `return null`. A guard that
  /// greps a method body for a token is not checking a branch.
  static String? coachVoiceSigningPath(String? stored) {
    if (stored == null || stored.isEmpty) return null;
    final fromUrl = coachVoiceObjectPath(stored);
    if (fromUrl != null) return fromUrl;
    // A bare object path this code wrote itself. Anything else — another
    // bucket, a foreign host, a relative fragment — is not signable.
    if (stored.startsWith('voice/') && !stored.contains('://')) return stored;
    return null;
  }

  /// M25 · TIDY3 (FIX4b note 2, REVIEW_FIX4b R-3): a single sign goes to
  /// `'$url/object/sign/coach-media/$path'` through `Uri.parse`, which decodes
  /// `%2e` to `.`, turns `\` into `/` and removes dot segments. So a stored
  /// `voice/%2e%2e/<x>`, `voice/..\<x>`, or a legacy URL naming
  /// `coach-media/%2e%2e/...` or a non-voice object signed another object.
  /// Whichever branch of [coachVoiceSigningPath] it came from, the path signed
  /// is now `voice/…` with every segment URL-stable ([isUrlStableSegment];
  /// M26 · W3 · M25-FIN-04: the shared rule, core/utils/
  /// storage_path_segment.dart, with this path shape kept here), which a URL
  /// parse leaves exactly as it is: the object signed is the path checked. The
  /// app's writer (`voice/<uid>/<exerciseId>-<ms>.<ext>`, [uploadCoachVoice])
  /// and its legacy public URL still pass. Anything else is not signed, as a
  /// value that is not a coach-media reference. [coachVoiceSigningPath]
  /// itself is unchanged: its delete callers send the path in a request
  /// body, which no URL parse touches.
  static bool _signsAsChecked(String path) {
    final s = path.split('/');
    return s.length > 1 && s.first == 'voice' && s.every(isUrlStableSegment);
  }

  Future<String?> signedCoachVoiceUrl(String stored) async {
    final path = coachVoiceSigningPath(stored);
    lastError = null; // never report an earlier call's error
    if (path == null) return null;
    if (!_signsAsChecked(path)) {
      // M26 · W3 · REVIEW_TIDY3 T-3: a refused coach-media path is recorded
      // (as the client page's refused photo is), never the path; the
      // answer is unchanged (null, no lastError).
      reportError('CustomExerciseService.signedCoachVoiceUrl.refused',
          StateError('a stored voice value is not a plain voice path'));
      return null;
    }
    try {
      return await _db.storage.from('coach-media').createSignedUrl(path, 3600);
    } catch (e, st) {
      _failed('signedCoachVoiceUrl', e, st);
      return null;
    }
  }

  /// Attach/replace the coach's voice note on their overlay (with expiry).
  ///
  /// P0-FL-59d · for anyone but [expectedUid] — the coach whose recording was
  /// uploaded — nothing is sent. False (with [lastError] set and the failure
  /// recorded) when signed out or no row was written, too.
  ///
  /// M24 · PS-I4-05 (b) · [replaces] is the voice note the overlay named
  /// before this one. Once the row names the new recording, the old one is
  /// removed (`_dropCoachVoice`): it was left in the public bucket, listable
  /// by any signed-in member, with nothing pointing at it -- what SEC-VOICE-1's
  /// deletion arm removes for a cleared note. Only after the row is written,
  /// so a failed save keeps the note there is. A failed removal is recorded;
  /// the answer is unchanged.
  Future<bool> setCoachVoice(String exerciseId, String url, int durationMs, DateTime? expiresAt,
      {String? expectedUid, String? replaces}) async {
    lastError = null; // never report an earlier call's error
    _voiceKnownUnsaved = null;
    try {
      final uid = _db.auth.currentUser?.id;
      if (expectedUid != null && _accountChanged('setCoachVoice', expectedUid)) {
        _voiceKnownUnsaved = url; // nothing was sent
        return false;
      }
      if (uid == null) {
        _voiceKnownUnsaved = url;
        _failed('setCoachVoice', 'No voice note was sent');
        return false;
      }
      final res = await _db.from('coach_exercise_media').upsert({
        'coach_id': uid, 'exercise_id': exerciseId,
        'voice_url': url, 'voice_duration_ms': durationMs,
        'voice_expires_at': expiresAt?.toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, onConflict: 'coach_id,exercise_id').select('exercise_id');
      if ((res as List).isEmpty) {
        _voiceKnownUnsaved = url;
        _failed('setCoachVoice', 'No voice note was sent');
        return false;
      }
      final old = coachVoiceSigningPath(replaces);
      if (old != null && old != coachVoiceSigningPath(url)) {
        await _dropCoachVoice(old, uid, 'CustomExerciseService.setCoachVoice.cleanup');
      }
      return true;
    } catch (e, st) {
      if (writeRefused(e)) {
        _voiceKnownUnsaved = url;
        _failed('setCoachVoice', e, st);
      } else {
        // X2b · the row may name [url] now: the recording is kept, and this
        // one record of the failure says which (so the leftover can be found).
        _failed('setCoachVoice', e, st,
            {'kept_unconfirmed': coachVoiceSigningPath(url) ?? url});
      }
      return false;
    }
  }

  /// M24 · PS-I4-05 (a) · a recording [uploadCoachVoice] stored for
  /// [expectedUid] whose overlay row was never written ([setCoachVoice] false).
  /// No row names it, so it is removed: left, it stayed in the public bucket
  /// and every retry added another. A failed removal is recorded, never said
  /// and never put in [lastError] -- the caller says why the note was not sent.
  ///
  /// X2b (REVIEW_I4_X2 F1) · only when [setCoachVoice] KNOWS it did not write
  /// it (no row, nothing sent, or refused: [writeRefused]), as the avatar
  /// (SA-7) and transformation uploads remove theirs. After any other failure
  /// the row may name it, and removing it would leave every client a note that
  /// cannot play: it is kept, and [setCoachVoice]'s record names it.
  Future<void> discardUnsavedCoachVoice(String path, {required String? expectedUid}) async {
    final uid = expectedUid ?? _uid;
    final p = coachVoiceSigningPath(path);
    if (uid == null || p == null) return;
    if (p != coachVoiceSigningPath(_voiceKnownUnsaved)) return;
    await _dropCoachVoice(p, uid, 'CustomExerciseService.discardUnsavedCoachVoice');
  }

  /// M24 · PS-I4-05 · removes [path], a recording of coach [uid]'s that no row
  /// names any more, the way `clearCoachVoice` removes a cleared one: `remove`
  /// does not throw for an object it may not delete, so an empty answer is
  /// checked (`_coachMediaExists`) -- gone is fine, still there is a failure.
  ///
  /// Only [uid]'s own `voice/<uid>/<name>`: coach-media's delete policy is the
  /// uploader's (199), and a value this code did not write is never a target.
  /// Nothing is asked once someone else is signed in. Never throws: a failure
  /// is recorded under [origin] (with the path, so the leftover can be found)
  /// and the caller's outcome is unchanged.
  Future<void> _dropCoachVoice(String path, String uid, String origin) async {
    final own = 'voice/$uid/';
    if (!path.startsWith(own) || path.substring(own.length).contains('/')) return;
    void requireUploader() {
      if (_uid != uid) {
        throw StateError('voice note $path could not be removed: its coach is '
            'no longer signed in');
      }
    }

    try {
      requireUploader();
      final removed = await _db.storage.from('coach-media').remove([path]);
      if (removed.isNotEmpty) return;
      requireUploader();
      if (await _coachMediaExists(path)) {
        throw StateError('voice note $path is still in storage after remove');
      }
    } catch (e, st) {
      reportError(origin, e, st);
    }
  }

  /// The object path inside `coach-media` for a stored voice **URL**.
  ///
  /// Parses the public-URL form ONLY — everything after the bucket segment.
  /// Returns null for anything that is not a `coach-media` public URL, so a
  /// malformed or foreign value never turns into a delete against a path this
  /// code did not create.
  ///
  /// SEC-VOICE-2: `uploadCoachVoice` no longer returns a public URL, so this
  /// now handles **legacy rows only**. Callers that resolve a *stored* value
  /// must use `coachVoiceSigningPath`, which accepts both forms — using this
  /// one directly silently skips every row written after SEC-VOICE-2.
  static String? coachVoiceObjectPath(String? publicUrl) {
    if (publicUrl == null) return null;
    const marker = '/object/public/coach-media/';
    final i = publicUrl.indexOf(marker);
    if (i < 0) return null;
    final path = publicUrl.substring(i + marker.length).split('?').first;
    return path.isEmpty ? null : path;
  }

  /// SEC-VOICE-1 (deletion arm). Clearing a voice note used to null the row's
  /// columns and **leave the audio in place**:
  ///
  /// ```dart
  /// await _db.from('coach_exercise_media').update({'voice_url': null, ...});
  /// return true;   // the object is still in the bucket
  /// ```
  ///
  /// `coach-media` is a PUBLIC bucket — verified live: it serves the public
  /// object route unauthenticated, while `progress-photos`, `chat-media` and
  /// `messages` refuse it. So a coach removed a voice note, the app stopped
  /// showing it, and the recording stayed permanently fetchable by anyone who
  /// had ever held the URL. The row even carries `voice_expires_at`, an expiry
  /// the object never honoured.
  ///
  /// The object is now removed first. If that fails the row is left alone, so
  /// the note stays visible and retryable rather than the app claiming a
  /// deletion it did not perform.
  ///
  /// Making the bucket private is the other half and is a migration —
  /// wave-governed, not taken here.
  ///
  /// P0-FL-53a · false (with [lastError] set and the failure recorded) when
  /// the removal or the row update failed, or the update matched no row while
  /// there was a row to clear. No row at all is nothing to clear (true).
  ///
  /// P0-FL-59d · for anyone but [expectedUid] nothing is sent; every later
  /// step re-checks the coach it started for.
  Future<bool> clearCoachVoice(String exerciseId, {String? expectedUid}) async {
    lastError = null; // never report an earlier call's error
    try {
      final uid = _db.auth.currentUser?.id;
      if (expectedUid != null && _accountChanged('clearCoachVoice', expectedUid)) {
        return false;
      }
      if (uid == null) {
        lastError = 'No voice note was removed';
        reportError('CustomExerciseService.clearCoachVoice', lastError!);
        return false;
      }

      final row = await _db.from('coach_exercise_media')
          .select('voice_url')
          .eq('coach_id', uid)
          .eq('exercise_id', exerciseId)
          .maybeSingle();
      // SEC-VOICE-2. This resolved the delete target with
      // `coachVoiceObjectPath`, which ONLY parses a full public URL. Once
      // `uploadCoachVoice` began storing a bare object path, that returned
      // null, the `remove()` below was skipped, the row was nulled and this
      // method returned `true` — silently restoring the very defect it was
      // written to fix: the app reports the note deleted and the recording
      // stays in the bucket.
      //
      // `coachVoiceSigningPath` normalises BOTH forms, so legacy rows holding
      // a public URL and new rows holding a path both resolve. It is the same
      // normalisation the render path uses, which is the point: one stored
      // value, one resolver.
      final path = coachVoiceSigningPath(row?['voice_url'] as String?);
      if (_accountChanged('clearCoachVoice', uid)) return false;
      if (path != null) {
        // Deliberately NOT swallowed: if the recording cannot be removed, the
        // app must not report the note as deleted.
        final removed = await _db.storage.from('coach-media').remove([path]);
        // P0-FL-57a · `remove` does not throw when it may not delete the
        // object: it answers with the objects it removed. None means already
        // absent (a retry after a lost reply: carry on) or still there — and
        // then the note is not deleted.
        if (removed.isEmpty) {
          // M25 · X-6 · P0-FL-59d: the remove is a wait in which someone else
          // can sign in (or nobody). The list is asked for by the coach who
          // started, or not at all, with the outcome of the check before the
          // update below.
          if (_accountChanged('clearCoachVoice', uid)) return false;
          if (await _coachMediaExists(path)) {
            lastError = 'No voice note was removed';
            reportError('CustomExerciseService.clearCoachVoice', lastError!);
            return false;
          }
        }
      }

      if (row == null) return true; // no overlay row: nothing to clear
      if (_accountChanged('clearCoachVoice', uid)) return false;
      final res = await _db.from('coach_exercise_media').update({
        'voice_url': null, 'voice_duration_ms': null, 'voice_expires_at': null,
      }).eq('coach_id', uid).eq('exercise_id', exerciseId).select('exercise_id');
      if ((res as List).isEmpty) {
        lastError = 'No voice note was removed';
        reportError('CustomExerciseService.clearCoachVoice', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.clearCoachVoice', e, st);
      return false;
    }
  }

  /// Whether [path] is still in `coach-media`. A failed check throws.
  ///
  /// `list`, not `exists()`: that is a HEAD, and the client reads any 400 —
  /// not only "no such object" — as absent.
  Future<bool> _coachMediaExists(String path) async {
    final cut = path.lastIndexOf('/');
    final name = path.substring(cut + 1);
    final found = await _db.storage.from('coach-media').list(
        path: cut < 0 ? '' : path.substring(0, cut),
        searchOptions: SearchOptions(search: name));
    return found.any((f) => f.name == name);
  }

  /// Raw exercise row by id (for prefilling the edit form with all columns).
  ///
  /// null = no such row. P0-FL-50a · a FAILED read throws (after being
  /// recorded): it returned null, leaving the edit form blank — and once a
  /// name was typed, Save wrote that blank form over the exercise.
  Future<Map<String, dynamic>?> getRawById(String id) async {
    try {
      final row = await _db.from('custom_exercises').select().eq('id', id).maybeSingle();
      return row;
    } catch (e, st) {
      reportError('CustomExerciseService.getRawById', e, st);
      rethrow;
    }
  }

  /// Fetch a single exercise by slug (to refresh the detail after enrichment).
  ///
  /// null = no such row. P0-FL-50a · a failed read throws (after being
  /// recorded) instead of looking like "nothing to refresh".
  ///
  /// N11 · a slug is unique per author (`uq_custom_exercises_coach_slug`), not
  /// overall, so a private copy can share a global exercise's slug.
  /// `maybeSingle()` then threw on the two rows. Now: the caller's own row,
  /// else the global one, else the newest other row visible -- never a throw
  /// for there being more than one.
  Future<ExerciseDetail?> getExerciseBySlug(String slug) async {
    try {
      final rows = List<Map<String, dynamic>>.from(await _db
          .from('custom_exercises')
          .select()
          .eq('slug', slug)
          .order('created_at', ascending: false)
          .order('id', ascending: true)
          .limit(50));
      if (rows.isEmpty) return null;
      final uid = _uid;
      final row = rows.firstWhere((r) => uid != null && r['coach_id'] == uid,
          orElse: () => rows.firstWhere((r) => r['visibility'] == 'global',
              orElse: () => rows.first));
      return ExerciseDetail.fromJson(row);
    } catch (e, st) {
      reportError('CustomExerciseService.getExerciseBySlug', e, st);
      rethrow;
    }
  }

  // ── Update ────────────────────────────────────────────────────────────────

  /// P0-FL-57a · false (with [lastError] set and the failure recorded) when
  /// the update failed OR changed no row.
  Future<bool> updateExercise(String id, Map<String, dynamic> updates) async {
    lastError = null; // S3: never report an earlier call's error
    try {
      // .select() so an RLS-filtered update (0 rows, no error) is detectable.
      final res = await _db.from('custom_exercises').update(updates).eq('id', id).select('id');
      if ((res as List).isEmpty) {
        _failed('updateExercise', "You don't have permission to edit this exercise");
        return false;
      }
      return true;
    } catch (e, st) {
      _failed('updateExercise', e, st);
      return false;
    }
  }

  // ── Delete ────────────────────────────────────────────────────────────────

  /// P0-FL-50a · false (with [lastError] set and the failure recorded) when
  /// the delete failed OR removed nothing — an RLS-filtered delete answers
  /// with no error and no row, which was reported as deleted.
  ///
  /// M24 · PS-I4-05 (c) · the coach's own voice note on the exercise is
  /// removed with it. `coach_exercise_media` goes `on delete cascade` (097),
  /// taking the only record of the recording's path, and the recording stayed
  /// in the public bucket for good. Its path is read first and the object
  /// removed once the delete succeeded (coach-media's delete policy does not
  /// need the row), so a delete that fails keeps the exercise AND its note. A
  /// failed lookup or removal is recorded; the delete's answer is unchanged.
  ///
  /// X2b (REVIEW_I4_X2 F7) · a failed lookup is recorded once the delete's
  /// outcome is known, and not when the delete failed for the same reason
  /// (both got no answer): one failed delete, one record.
  Future<bool> deleteExercise(String id) async {
    lastError = null; // never report an earlier call's error
    const cleanup = 'CustomExerciseService.deleteExercise.cleanup';
    final uid = _uid;
    String? voice;
    (Object, StackTrace)? lookupFailed;
    void recordLookup({Object? deleteFailed}) {
      final f = lookupFailed;
      if (f == null) return;
      if (deleteFailed != null && isNetworkFailure(f.$1) && isNetworkFailure(deleteFailed)) {
        return; // the same failure: the delete's record is the one
      }
      reportError(cleanup, f.$1, f.$2);
    }

    // M25 · S1-R1 · nobody signed in: nothing is sent (the DELETE went out
    // with the anon key), as every sibling's null arm (setCoachVoice et al.).
    if (uid == null) {
      lastError = 'No exercise was deleted';
      reportError('CustomExerciseService.deleteExercise', lastError!);
      return false;
    }
    try {
      final row = await _db.from('coach_exercise_media')
          .select('voice_url')
          .eq('coach_id', uid)
          .eq('exercise_id', id)
          .maybeSingle();
      voice = coachVoiceSigningPath(row?['voice_url'] as String?);
    } catch (e, st) {
      lookupFailed = (e, st);
    }
    // M25 · C-4 · P0-FL-59d · the lookup is a wait in which someone else
    // can sign in (or nobody): the delete goes out as [uid] or not at all.
    if (_accountChanged('deleteExercise', uid)) return false;
    try {
      final res = await _db.from('custom_exercises').delete().eq('id', id).select('id');
      if ((res as List).isEmpty) {
        recordLookup(deleteFailed: 'No exercise was deleted');
        lastError = 'No exercise was deleted';
        reportError('CustomExerciseService.deleteExercise', lastError!);
        return false;
      }
      recordLookup();
      if (voice != null) await _dropCoachVoice(voice, uid, cleanup);
      return true;
    } catch (e, st) {
      recordLookup(deleteFailed: e);
      lastError = e;
      reportError('CustomExerciseService.deleteExercise', e, st);
      return false;
    }
  }

  // ── Submit to Global Library ──────────────────────────────────────────────

  /// P0-FL-53a · false (with [lastError] set and the failure recorded) when
  /// the update failed OR changed no row — an RLS-filtered update answers
  /// with no error and no row, which was reported as "Published".
  Future<bool> submitForGlobalLibrary(String exerciseId) async {
    lastError = null; // never report an earlier call's error
    try {
      final res = await _db.from('custom_exercises').update({
        // Platform-wide publishing: goes live for all clients immediately.
        'submission_status': 'approved',
        'submitted_at': DateTime.now().toUtc().toIso8601String(),
        'visibility': 'global',
      }).eq('id', exerciseId).select('id');
      if ((res as List).isEmpty) {
        lastError = 'No exercise was submitted';
        reportError('CustomExerciseService.submitForGlobalLibrary', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.submitForGlobalLibrary', e, st);
      return false;
    }
  }

  // ── Admin: Global Library moderation (EL-005) ─────────────────────────────

  /// Pending global-library submissions awaiting admin review.
  Future<List<ExerciseDetail>> getPendingGlobalSubmissions() async {
    try {
      final rows = await _db
          .from('custom_exercises')
          .select()
          .eq('submission_status', 'pending')
          .order('submitted_at');
      return (rows as List).map((r) => ExerciseDetail.fromJson(r)).toList();
    } catch (e, st) {
      // P0-FL-50a · a failed read is not "no pending submissions": recorded
      // and rethrown, so the review queue says it couldn't load.
      reportError('CustomExerciseService.getPendingGlobalSubmissions', e, st);
      rethrow;
    }
  }

  /// Admin approves a submission → it becomes globally visible.
  ///
  /// P0-FL-50a · false (with [lastError] set and the failure recorded) when
  /// the update failed or changed no row (RLS filters silently).
  Future<bool> approveGlobalExercise(String exerciseId) async {
    lastError = null; // never report an earlier call's error
    try {
      // I-COM-03(a) / 3A-9: `approved_by` never existed, so this update once
      // always 400'd. Phase 5 (228): the editorial reviewer column
      // `last_reviewed_by` is written only by a recorded content review
      // (record_exercise_review), so it is NOT sent here -- 228 refuses it with
      // 42501, admins included. Approving a submission is the publication act;
      // 241's audit trigger records it and its actor.
      final res = await _db.from('custom_exercises').update({
        'submission_status': 'approved',
        'visibility': 'global',
        'approved_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', exerciseId).select('id');
      if ((res as List).isEmpty) {
        lastError = 'No exercise was approved';
        reportError('CustomExerciseService.approveGlobalExercise', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.approveGlobalExercise', e, st);
      return false;
    }
  }

  /// Admin rejects a submission → reverts to the coach's private library.
  /// P0-FL-50a · false (lastError set, recorded) on a failure or 0-row update.
  Future<bool> rejectGlobalExercise(String exerciseId) async {
    lastError = null; // never report an earlier call's error
    try {
      final res = await _db.from('custom_exercises').update({
        'submission_status': 'rejected',
        'visibility': 'private',
      }).eq('id', exerciseId).select('id');
      if ((res as List).isEmpty) {
        lastError = 'No exercise was rejected';
        reportError('CustomExerciseService.rejectGlobalExercise', lastError!);
        return false;
      }
      return true;
    } catch (e, st) {
      lastError = e;
      reportError('CustomExerciseService.rejectGlobalExercise', e, st);
      return false;
    }
  }

  // ── Image / Video Upload ──────────────────────────────────────────────────

  /// The object path for a newly uploaded exercise image or video.
  ///
  /// Migration 210 binds a published exercise to the objects its row points
  /// at: once an exercise is global and under review or approved, the object
  /// behind its URL can no longer be overwritten (only a content editor may),
  /// and a row may only reference `exercises/<its own id>/<file>` with a file
  /// name of letters, digits, `.`, `_` and `-`. So every upload is a NEW
  /// object (a timestamped name, never `upsert`), and replacing a picture is
  /// "upload new, then repoint the row" — the row write is where publishing is
  /// reviewed. Pure, so the naming rule is asserted directly.
  static String exerciseMediaPath(
      String exerciseId, String stem, String ext, int stamp) {
    String clean(String s, String fallback) {
      final c = s
          .toLowerCase()
          .replaceAll(RegExp(r'\s+'), '_')
          .replaceAll(RegExp(r'[^a-z0-9_-]'), '')
          .replaceAll(RegExp(r'^[_-]+'), '');
      return c.isEmpty ? fallback : c;
    }

    return 'exercises/$exerciseId/${clean(stem, 'media')}-$stamp.${clean(ext, 'bin')}';
  }

  Future<String?> uploadImage(Uint8List bytes, String ext, String exerciseId) async {
    try {
      final path = exerciseMediaPath(
          exerciseId, 'image', ext, DateTime.now().millisecondsSinceEpoch);
      await _db.storage.from('exercise-media').uploadBinary(
        path,
        bytes,
        // M25 · PS-I4-17: a known kind's real type (`image/$ext` sent a .jpg
        // as `image/jpg`, which is not a type). The screen picks [ext] with
        // `pickedPhotoExtKeepingPlain`. FIX6 · M25-FIN-01 (and W45b, REVIEW_W4
        // F1): any other plain extension (.bmp, .avif, .heif, .gif, …) is sent
        // as `image/<ext>`, as before, until PS-X2-F3 is decided.
        fileOptions: FileOptions(
            upsert: false, contentType: photoMimeKeepingPlain(ext)),
      );
      return _db.storage.from('exercise-media').getPublicUrl(path);
    } catch (e) { lastError = e; return null; }
  }

  /// M25 · PS-I4-17: the known video kinds, each with its real type
  /// (`video/$ext` sent a .mov as `video/mov`; QuickTime is
  /// `video/quicktime`). FIX6 · M25-FIN-01: any other PLAIN extension (.avi,
  /// .mkv, .3gp, …) goes up as before, under its own extension and as
  /// `video/<ext>`, until the allow-list question (PS-X2-F3) is decided (W4
  /// had made each an mp4). Only an extension that is not plain (`mp4#2`), or
  /// none, goes up as mp4, the triage's default: the start put `mp42` in the
  /// key and sent `video/mp4#2`.
  static const _videoTypes = {
    'mp4': 'video/mp4',
    'mov': 'video/quicktime',
    'webm': 'video/webm',
    'm4v': 'video/x-m4v',
  };

  Future<String?> uploadVideo(Uint8List bytes, String ext, String exerciseId, String label) async {
    try {
      final e = ext.toLowerCase();
      // M26 · W3 (REVIEW_FIX6 F2): `-` and `_` are plain too (.my_mov), as
      // the M25 start kept them; FIX6 had made them mp4. M27 · B5 · D-16:
      // the photo uploads' own definition of plain, not a second spelling.
      final kind = isPlainExt(e) ? e : 'mp4';
      final path = exerciseMediaPath(exerciseId, 'video_$label', kind,
          DateTime.now().millisecondsSinceEpoch);
      await _db.storage.from('exercise-media').uploadBinary(
        path,
        bytes,
        fileOptions: FileOptions(
            upsert: false, contentType: _videoTypes[kind] ?? 'video/$kind'),
      );
      return _db.storage.from('exercise-media').getPublicUrl(path);
    } catch (e) { lastError = e; return null; }
  }

  /// RV4-1 / OD-43 (migration 224). Asks the server (edge function
  /// `bind-exercise-media`, service role) to copy an upload of this exercise
  /// into the server-only `exercise-media/published/` namespace and answers the
  /// copy's public URL -- an object no client can ever obtain a signed upload
  /// URL for, so the bytes a published exercise serves cannot be swapped by a
  /// signed upload URL issued before publishing.
  ///
  /// Null when [uploadedUrl] is not an upload of [exerciseId], or the server
  /// did not bind it (not deployed, refused, offline): the caller then keeps
  /// the upload's own URL, exactly as before 224. Under OD-43 variant (a) the
  /// server refuses to publish an unbound URL, and the row write that follows
  /// reports it. Never throws; never trusts an answer that is not a copy of
  /// this exercise's same file.
  Future<String?> bindExerciseMedia(String exerciseId, String uploadedUrl) async {
    bindError = null;
    final name = ExerciseMediaRef.uploadedObjectName(uploadedUrl, exerciseId);
    if (name == null) return null;
    String? bound;
    try {
      final res = await _db.functions.invoke('bind-exercise-media',
          body: {'exercise_id': exerciseId, 'source': name});
      final data = res.data;
      final url = data is Map ? data['url'] : null;
      final file = name.substring(name.lastIndexOf('/') + 1);
      if (url is String &&
          ExerciseMediaRef.isBoundCopy(url, exerciseId) &&
          (url.split('?').first.endsWith('/$file'))) {
        bound = url;
      }
    } catch (e) {
      // Not deployed, refused or offline: the caller keeps the upload's URL
      // (kept apart from lastError, which the save flow reports per step).
      bindError = e;
    }
    return bound;
  }

  /// Why the last [bindExerciseMedia] did not bind (null: it did, or it was
  /// not asked to). Diagnostic only; never shown as a save failure.
  Object? bindError;
}
