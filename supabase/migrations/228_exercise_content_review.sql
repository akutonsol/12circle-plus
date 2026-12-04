-- Migration 228. Exercise content: a recorded human review decision, no approval without one,
-- and a read-only readiness report. (OD-34 foundation, decision-independent part.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["228"]. Depends on 083 (content_status / human_reviewed /
-- last_reviewed_* columns, exercise_content_versions, snapshot_exercise_content,
-- review_exercise_content, is_content_editor), 058 (exercise_media, exercise_modifications),
-- 087 (exercise_intelligence), 227 (nothing of it; numbered after it only).
-- Adds one table, one trigger, three functions and replaces review_exercise_content with the
-- same signature and the same effect plus an audit row. No data is changed.
--
-- THE THREE STATUS FIELDS ON custom_exercises (documented here because nothing else does)
--   visibility + submission_status  -- WHO MAY READ the row. The client-visible library is
--        exactly visibility = 'global' AND submission_status = 'approved' (RLS policy "all read
--        global exercises", 058/062). This pair is the ONLY gate on client visibility today.
--   status (057; draft | published | archived) -- "app publish state". Default 'published', all
--        621 seeded rows are 'published', and no policy, view or app read filters on it.
--   content_status (083; draft .. published) + human_reviewed -- the editorial axis. Nothing
--        that serves content to a client reads either: an exercise whose content no person has
--        reviewed is shown to clients exactly like one that has been. Which field should gate
--        client visibility of CONTENT is an owner decision (OD-34); this migration does not
--        change who sees what.
--
-- THE DEFECTS (supabase/tests/local/exercise_identity_227_230_replay.sql, rows RV*)
--   RV-1 enrich-exercise-content (service role) writes AI text with content_status 'approved'
--        whenever the model reports confidence > 90 -- the model grades its own output and
--        the row reads as approved with no human involved. (The function is fixed in this
--        branch; this migration makes the database refuse it from any client or service path.)
--   RV-2 a coach can set content_status 'approved'/'published', human_reviewed = true and
--        last_reviewed_by/at on their OWN exercise by a direct UPDATE ("coaches manage own
--        exercises"), i.e. mark their own content reviewed.
--   RV-3 review_exercise_content records only a content snapshot with source 'review_<status>';
--        no decision row, no previous status, no note.
--
-- THE RULES
--   1. custom_exercises_review_gate (BEFORE INSERT OR UPDATE, SECURITY INVOKER so current_user
--      is the writing role): for a client or service write (authenticated, anon, service_role)
--      the row may not ENTER content_status 'approved' or 'published', may not turn
--      human_reviewed on, and may not set or change last_reviewed_by / last_reviewed_at.
--      Definer functions (the review RPCs, seeds) and migrations are untouched. Leaving an
--      approved state (e.g. AI text sent back to 'under_review') stays allowed.
--   2. exercise_review_decisions: append-only audit. One row per review decision, written only
--      by record_exercise_review(): exercise, reviewer, from/to content_status, the content
--      version it was taken on, an md5 of the reviewed content, which fields were present, an
--      optional note. RLS: content editors and admins read; nobody inserts, updates or deletes
--      directly.
--   3. record_exercise_review(exercise, status, note) -- content editors only (is_content_editor:
--      admin, content_manager). review_exercise_content(id, status) keeps its signature and
--      effect and now goes through it (note NULL). Nothing approves automatically.
--   4. exercise_content_readiness() / exercise_content_readiness_summary() -- read-only, content
--      editors/admins (and the service path). Per exercise: is each field present, is it
--      reviewed, has it changed since the review; per field: reviewed / seeded (present but not
--      reviewed) / missing. "Taxonomy spelling" flags a muscle/equipment value that is a case or
--      underscore variant of a more common spelling (e.g. 'rear_delts' beside 'Rear Delts');
--      synonym-level normalisation is a PROPOSAL only
--      (docs/exercise_content/taxonomy_*_proposal.csv), not applied.
--
-- Reversible:
--   DROP TRIGGER custom_exercises_review_gate ON public.custom_exercises;
--   re-apply 083's review_exercise_content; DROP FUNCTION record_exercise_review,
--   exercise_content_readiness, exercise_content_readiness_summary, exercise_content_hash,
--   exercise_review_gate; DROP TABLE exercise_review_decisions (loses the audit rows).

BEGIN;

-- ── 1. No approval except through a recorded review ─────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.exercise_review_gate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon', 'service_role') THEN
    RETURN NEW;                       -- a definer function, a seed, a migration
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.content_status IN ('approved', 'published') OR NEW.human_reviewed
       OR NEW.last_reviewed_by IS NOT NULL OR NEW.last_reviewed_at IS NOT NULL THEN
      RAISE EXCEPTION 'exercise content is approved only by a recorded human review (record_exercise_review)'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF (NEW.content_status IN ('approved', 'published')
        AND NEW.content_status IS DISTINCT FROM OLD.content_status)
     OR (NEW.human_reviewed AND NOT OLD.human_reviewed)
     OR NEW.last_reviewed_by IS DISTINCT FROM OLD.last_reviewed_by
     OR NEW.last_reviewed_at IS DISTINCT FROM OLD.last_reviewed_at THEN
    RAISE EXCEPTION 'exercise content is approved only by a recorded human review (record_exercise_review)'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.exercise_review_gate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS custom_exercises_review_gate ON public.custom_exercises;
CREATE TRIGGER custom_exercises_review_gate
  BEFORE INSERT OR UPDATE ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.exercise_review_gate();

-- ── 2. The audit of review decisions ────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS public.exercise_review_decisions (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  exercise_id      uuid REFERENCES public.custom_exercises(id) ON DELETE SET NULL,
  exercise_slug    text,
  exercise_name    text NOT NULL,
  reviewer_id      uuid NOT NULL REFERENCES public.user_profiles(id),
  from_status      text,
  to_status        text NOT NULL,
  content_version  int,
  content_md5      text NOT NULL,
  fields_present   text[] NOT NULL DEFAULT '{}',
  note             text,
  created_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_exercise_review_decisions_exercise
  ON public.exercise_review_decisions (exercise_id, created_at DESC);

ALTER TABLE public.exercise_review_decisions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "content editors read review decisions" ON public.exercise_review_decisions;
CREATE POLICY "content editors read review decisions" ON public.exercise_review_decisions
  FOR SELECT TO authenticated USING (public.is_content_editor());
REVOKE ALL ON public.exercise_review_decisions FROM anon, authenticated;
GRANT SELECT ON public.exercise_review_decisions TO authenticated;

-- The reviewed content, as snapshot_exercise_content (083) snapshots it, plus the description.
CREATE OR REPLACE FUNCTION public.exercise_content_hash(p_id uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT md5(jsonb_build_object(
      'description', ce.description,
      'instructions', ce.instructions, 'coaching_cues', ce.coaching_cues,
      'common_mistakes', ce.common_mistakes, 'beginner_modification', ce.beginner_modification,
      'advanced_progression', ce.advanced_progression, 'alternatives', ce.alternatives,
      'contraindications', ce.contraindications)::text)
    FROM custom_exercises ce WHERE ce.id = p_id;
$$;
REVOKE ALL ON FUNCTION public.exercise_content_hash(uuid) FROM PUBLIC, anon, authenticated;

-- ── 3. Recording a decision ─────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.record_exercise_review(
  p_exercise_id uuid, p_status text, p_note text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  ex custom_exercises%rowtype;
  v_version int;
  v_fields text[];
  v_decision uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_content_editor() THEN
    RAISE EXCEPTION 'forbidden: only a content editor records a review' USING ERRCODE = '42501';
  END IF;
  IF p_status IS NULL OR p_status NOT IN
     ('under_review', 'needs_revision', 'approved', 'published', 'archived') THEN
    RAISE EXCEPTION 'invalid target status %', p_status USING ERRCODE = '22023';
  END IF;
  SELECT * INTO ex FROM custom_exercises WHERE id = p_exercise_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'exercise % not found', p_exercise_id USING ERRCODE = 'P0002';
  END IF;

  v_fields := array_remove(ARRAY[
    CASE WHEN btrim(coalesce(ex.description, '')) <> '' THEN 'description' END,
    CASE WHEN cardinality(ex.instructions) > 0 THEN 'instructions' END,
    CASE WHEN cardinality(ex.coaching_cues) > 0 THEN 'coaching_cues' END,
    CASE WHEN cardinality(ex.common_mistakes) > 0 THEN 'common_mistakes' END,
    CASE WHEN cardinality(ex.contraindications) > 0 THEN 'contraindications' END,
    CASE WHEN btrim(coalesce(ex.beginner_modification, '')) <> '' THEN 'beginner_modification' END,
    CASE WHEN btrim(coalesce(ex.advanced_progression, '')) <> '' THEN 'advanced_progression' END,
    CASE WHEN cardinality(ex.alternatives) > 0 THEN 'alternatives' END], NULL);

  v_version := public.snapshot_exercise_content(p_exercise_id, 'review_' || p_status, NULL, v_uid);

  INSERT INTO exercise_review_decisions
    (exercise_id, exercise_slug, exercise_name, reviewer_id, from_status, to_status,
     content_version, content_md5, fields_present, note)
  VALUES (p_exercise_id, ex.slug, ex.name, v_uid, ex.content_status, p_status,
          v_version, public.exercise_content_hash(p_exercise_id), v_fields,
          nullif(btrim(coalesce(p_note, '')), ''))
  RETURNING id INTO v_decision;

  -- 083's effect, unchanged.
  UPDATE custom_exercises SET
    content_status   = p_status,
    human_reviewed   = CASE WHEN p_status IN ('approved','published','needs_revision')
                            THEN true ELSE human_reviewed END,
    last_reviewed_at = now(),
    last_reviewed_by = v_uid,
    status           = CASE WHEN p_status = 'published' THEN 'published' ELSE status END
  WHERE id = p_exercise_id;
  RETURN v_decision;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_exercise_review(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_exercise_review(uuid, text, text) TO authenticated;

-- Same signature and effect as 083; the decision is now recorded.
CREATE OR REPLACE FUNCTION public.review_exercise_content(p_id uuid, p_status text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF NOT public.is_content_editor() THEN RAISE EXCEPTION 'forbidden'; END IF;
  PERFORM public.record_exercise_review(p_id, p_status, NULL);
END;
$function$;
REVOKE ALL ON FUNCTION public.review_exercise_content(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_exercise_content(uuid, text) TO authenticated;

-- ── 4. Readiness (read-only) ────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.exercise_content_readiness()
RETURNS TABLE (
  exercise_id uuid, slug text, name text, scope text, client_visible boolean,
  visibility text, submission_status text, status text, content_status text,
  human_reviewed boolean, last_reviewed_at timestamptz, review_state text,
  has_description boolean, has_instructions boolean, has_cues boolean, has_mistakes boolean,
  has_media boolean, has_contraindications boolean, has_modifications boolean,
  has_intelligence boolean, taxonomy_populated boolean, taxonomy_spelling_normalised boolean)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_content_editor() THEN
    RAISE EXCEPTION 'exercise_content_readiness: content editors only' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  WITH spell AS (
    -- the most common raw spelling of each case/underscore-folded muscle or equipment value
    SELECT DISTINCT ON (f) f, v AS major FROM (
      SELECT lower(replace(btrim(v), '_', ' ')) AS f, v, count(*) AS n
        FROM custom_exercises c,
             LATERAL unnest(coalesce(c.primary_muscles, '{}') || coalesce(c.secondary_muscles, '{}')
                            || coalesce(c.equipment_required, '{}')
                            || ARRAY[c.muscle_group, c.equipment]) v
       WHERE v IS NOT NULL
       GROUP BY 1, 2) s
    ORDER BY f, n DESC, v
  ),
  last_review AS (
    SELECT DISTINCT ON (d.exercise_id) d.exercise_id, d.content_md5
      FROM exercise_review_decisions d
     WHERE d.to_status IN ('approved', 'published')
     ORDER BY d.exercise_id, d.created_at DESC
  )
  SELECT ce.id, ce.slug, ce.name,
         CASE WHEN ce.coach_id IS NULL THEN 'platform' ELSE 'coach' END,
         (ce.visibility = 'global' AND ce.submission_status = 'approved'),
         ce.visibility, ce.submission_status, ce.status, ce.content_status,
         ce.human_reviewed, ce.last_reviewed_at,
         CASE
           WHEN ce.human_reviewed AND ce.last_reviewed_by IS NOT NULL
                AND ce.content_status IN ('approved', 'published') THEN
             CASE WHEN lr.content_md5 IS NOT NULL
                       AND lr.content_md5 IS DISTINCT FROM public.exercise_content_hash(ce.id)
                  THEN 'reviewed_changed_since' ELSE 'reviewed' END
           WHEN ce.content_status = 'needs_revision' THEN 'needs_revision'
           WHEN ce.content_status IN ('approved', 'published') THEN 'unreviewed_marked_' || ce.content_status
           WHEN ce.content_status IN ('ai_generated', 'under_review') THEN 'awaiting_review'
           ELSE ce.content_status
         END,
         btrim(coalesce(ce.description, '')) <> '',
         cardinality(ce.instructions) > 0,
         cardinality(ce.coaching_cues) > 0 OR coalesce(ce.coaching_cues_by_level, '{}'::jsonb) <> '{}'::jsonb,
         cardinality(ce.common_mistakes) > 0 OR coalesce(ce.common_mistakes_detailed, '[]'::jsonb) <> '[]'::jsonb,
         btrim(coalesce(ce.image_url, '')) <> ''
           OR coalesce(ce.video_variants, '[]'::jsonb) <> '[]'::jsonb
           OR coalesce(ce.video_assets, '[]'::jsonb) <> '[]'::jsonb
           OR coalesce(ce.image_assets, '[]'::jsonb) <> '[]'::jsonb
           OR EXISTS (SELECT 1 FROM exercise_media m WHERE m.exercise_id = ce.id),
         cardinality(ce.contraindications) > 0
           OR EXISTS (SELECT 1 FROM exercise_modifications m
                       WHERE m.exercise_id = ce.id AND m.modification_type = 'contraindication'),
         cardinality(ce.beginner_modifications) > 0
           OR btrim(coalesce(ce.beginner_modification, '')) <> ''
           OR EXISTS (SELECT 1 FROM exercise_modifications m
                       WHERE m.exercise_id = ce.id AND m.modification_type = 'injury'),
         EXISTS (SELECT 1 FROM exercise_intelligence i WHERE i.exercise_id = ce.id),
         cardinality(ce.primary_muscles) > 0 AND ce.movement_pattern IS NOT NULL
           AND ce.category IS NOT NULL,
         NOT EXISTS (
           SELECT 1 FROM unnest(coalesce(ce.primary_muscles, '{}') || coalesce(ce.secondary_muscles, '{}')
                                || coalesce(ce.equipment_required, '{}')
                                || ARRAY[ce.muscle_group, ce.equipment]) v
             JOIN spell s ON s.f = lower(replace(btrim(v), '_', ' '))
            WHERE v IS NOT NULL AND v <> s.major)
    FROM custom_exercises ce
    LEFT JOIN last_review lr ON lr.exercise_id = ce.id
   ORDER BY ce.name, ce.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.exercise_content_readiness() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_content_readiness() TO authenticated, service_role;

-- Per field: reviewed (present on an exercise in review_state 'reviewed'), seeded (present,
-- not reviewed), missing. Same audience as exercise_content_readiness().
CREATE OR REPLACE FUNCTION public.exercise_content_readiness_summary(p_client_visible_only boolean DEFAULT true)
RETURNS TABLE (field text, total bigint, reviewed bigint, seeded bigint, missing bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_content_editor() THEN
    RAISE EXCEPTION 'exercise_content_readiness_summary: content editors only' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  WITH r AS (
    SELECT * FROM public.exercise_content_readiness() x
     WHERE NOT p_client_visible_only OR x.client_visible
  ), f AS (
    SELECT 'description' AS field, has_description AS present, review_state FROM r
    UNION ALL SELECT 'instructions', has_instructions, review_state FROM r
    UNION ALL SELECT 'coaching_cues', has_cues, review_state FROM r
    UNION ALL SELECT 'common_mistakes', has_mistakes, review_state FROM r
    UNION ALL SELECT 'media', has_media, review_state FROM r
    UNION ALL SELECT 'contraindications', has_contraindications, review_state FROM r
    UNION ALL SELECT 'modifications', has_modifications, review_state FROM r
    UNION ALL SELECT 'intelligence', has_intelligence, review_state FROM r
    UNION ALL SELECT 'taxonomy_populated', taxonomy_populated, review_state FROM r
    UNION ALL SELECT 'taxonomy_spelling_normalised', taxonomy_spelling_normalised, review_state FROM r
  )
  SELECT f.field, count(*),
         count(*) FILTER (WHERE f.present AND f.review_state = 'reviewed'),
         count(*) FILTER (WHERE f.present AND f.review_state IS DISTINCT FROM 'reviewed'),
         count(*) FILTER (WHERE NOT f.present)
    FROM f GROUP BY f.field ORDER BY f.field;
END;
$function$;
REVOKE ALL ON FUNCTION public.exercise_content_readiness_summary(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_content_readiness_summary(boolean) TO authenticated, service_role;

COMMIT;
