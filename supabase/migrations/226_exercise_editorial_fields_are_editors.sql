-- Migration 226. An exercise's editorial-review fields are written only by content editors and
-- the server: an author can no longer mark its own exercise as reviewed, published content or
-- high-confidence.
-- (Phase 5 storage/publishing run, 2026-12-03; goal 3 "review state and ownership".)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["226"]. Depends on 083 (083_exercise_content_pipeline: the columns,
-- is_content_editor, review_exercise_content) and 005 (custom_exercises and its
-- "coaches manage own exercises" FOR ALL policy).
--
-- THE DEFECT (supabase/tests/local/storage_access_225_226_replay.sh, FAIL rows on 000-225)
--   083 made content_status / human_reviewed / last_reviewed_at / last_reviewed_by an editorial
--   lifecycle that "only a human editor publishes" (review_exercise_content requires
--   is_content_editor()). But 005's "coaches manage own exercises" lets the author write EVERY
--   column of its own row, so any signed-in user (a client included: the policy has no role) can
--   insert or update its exercise as content_status 'published', human_reviewed true,
--   last_reviewed_by <an admin's id>, ai_confidence 100. The certification view (084/086/182)
--   reads exactly these columns: the forged row counts as exercise-library / AI-coach / premium
--   certified content, and names an admin as its reviewer.
--
-- THE RULE: for a caller with a user who is not a content editor (is_content_editor(): admin,
-- content_manager), an INSERT must leave these six columns at their defaults
-- (content_status 'draft', human_reviewed false, last_reviewed_at/by null, ai_confidence null,
-- content_version 1) and an UPDATE must not change them (42501). Content editors (the review RPC
-- and the editor screens) and the server (no user: migrations, the service-role enrichment
-- functions) are unchanged. The app never writes these columns (it submits through
-- review_exercise_content); it upserts its own fields only.
-- Decision-free: who may PUBLISH an exercise (submission_status / visibility, OD-10: D15 vs C-E,
-- G1 vs G2) is a different axis and is not touched.
--
-- Reversible: DROP TRIGGER exercise_editorial_fields_are_editors; DROP FUNCTION below.

BEGIN;

CREATE OR REPLACE FUNCTION public.enforce_exercise_editorial_fields()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF (SELECT auth.uid()) IS NULL OR public.is_content_editor() THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.content_status IS DISTINCT FROM 'draft'
       OR NEW.human_reviewed IS DISTINCT FROM false
       OR NEW.last_reviewed_at IS NOT NULL
       OR NEW.last_reviewed_by IS NOT NULL
       OR NEW.ai_confidence IS NOT NULL
       OR NEW.content_version IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'custom_exercises: review fields (content_status, human_reviewed, last_reviewed_*, ai_confidence, content_version) are set by content editors'
        USING ERRCODE = '42501';
    END IF;
  ELSIF NEW.content_status IS DISTINCT FROM OLD.content_status
     OR NEW.human_reviewed IS DISTINCT FROM OLD.human_reviewed
     OR NEW.last_reviewed_at IS DISTINCT FROM OLD.last_reviewed_at
     OR NEW.last_reviewed_by IS DISTINCT FROM OLD.last_reviewed_by
     OR NEW.ai_confidence IS DISTINCT FROM OLD.ai_confidence
     OR NEW.content_version IS DISTINCT FROM OLD.content_version THEN
    RAISE EXCEPTION 'custom_exercises: review fields (content_status, human_reviewed, last_reviewed_*, ai_confidence, content_version) are changed by content editors'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_exercise_editorial_fields() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS exercise_editorial_fields_are_editors ON public.custom_exercises;
CREATE TRIGGER exercise_editorial_fields_are_editors BEFORE INSERT OR UPDATE ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.enforce_exercise_editorial_fields();

COMMIT;
