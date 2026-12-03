-- Migration 223. A member's daily score stays inside what the app itself can write: each component
-- within the app's own maximum, the total equal to their sum, and only (about) today's row.
-- (Phase 5 scoring workstream; REVIEW_3 D9 / S-05 (daily_scores half) / P4-11 / X01.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["223"].
-- Depends on: 001 (daily_scores, "users manage own scores" FOR ALL), 136 (coach read policy).
--
-- THE DEFECT (supabase/tests/local/scoring_integrity_220_224_replay.sql, rows D01-D07)
--   daily_scores is written by the member's app (coach/data/score_service.dart _updatePointsOf: a
--   read-merge-upsert of five components and their total) under "users manage own scores" FOR ALL,
--   and read by the member's coach (dashboard, coach leaderboard, compliance). Nothing bounds it: a
--   member writes total_score 999999 (or 1e12) for any date, past or future, and rewrites history.
--
-- THE RULE -- read from the app, not chosen here:
--   * ScoreService caps each component: workout 30, nutrition 30, habits 20, check-in 10, community 10
--     (maxWorkout..maxCommunity), clamps at 0, and writes total_score as their sum. Two CHECK
--     constraints say exactly that (NOT VALID: existing rows are not re-checked or rewritten).
--   * The app writes the DEVICE's today (DateTime.now()), which is within one day of UTC. A trigger
--     lets a SIGNED-IN caller insert or update only a row dated UTC-1 .. UTC+1, and not rewrite an older
--     row. The service path (no auth.uid(): seeds, server jobs) is unchanged; the seeds already fit.
--   Not changed: who may read (coaches), DELETE of own rows (an owner question, REVIEW_3 O4), the
--   server not deriving the score (R-RM3-01 h: derive server-side -- owner), the app's read-then-upsert
--   race (REVIEW_3 D11; needs an RPC -- see the report).
-- If the owner changes the app's maxima, this constraint changes with them (one migration).
-- Rollback: ALTER TABLE public.daily_scores DROP CONSTRAINT daily_scores_components_within_app_maxima,
--   DROP CONSTRAINT daily_scores_total_is_component_sum; DROP TRIGGER trg_daily_scores_member_writes_today
--   ON public.daily_scores; DROP FUNCTION public.daily_scores_member_writes_today().

BEGIN;

ALTER TABLE public.daily_scores
  ADD CONSTRAINT daily_scores_components_within_app_maxima CHECK (
        coalesce(workout_points,   0) BETWEEN 0 AND 30
    AND coalesce(nutrition_points, 0) BETWEEN 0 AND 30
    AND coalesce(habits_points,    0) BETWEEN 0 AND 20
    AND coalesce(checkin_points,   0) BETWEEN 0 AND 10
    AND coalesce(community_points, 0) BETWEEN 0 AND 10) NOT VALID,
  ADD CONSTRAINT daily_scores_total_is_component_sum CHECK (
        total_score IS NULL
     OR total_score = coalesce(workout_points, 0) + coalesce(nutrition_points, 0) + coalesce(habits_points, 0)
                    + coalesce(checkin_points, 0) + coalesce(community_points, 0)) NOT VALID;

CREATE OR REPLACE FUNCTION public.daily_scores_member_writes_today()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_today date := (now() AT TIME ZONE 'UTC')::date;
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                                  -- service path (seeds, server jobs): unchanged
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
      RAISE EXCEPTION 'daily_scores: a day''s score is not moved to another member' USING ERRCODE = '42501';
    END IF;
    IF OLD.score_date IS NULL OR OLD.score_date NOT BETWEEN v_today - 1 AND v_today + 1 THEN
      RAISE EXCEPTION 'daily_scores: a past day''s score is not rewritten' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.score_date IS NULL OR NEW.score_date NOT BETWEEN v_today - 1 AND v_today + 1 THEN
    RAISE EXCEPTION 'daily_scores: a member writes only today''s score' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.daily_scores_member_writes_today() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_daily_scores_member_writes_today ON public.daily_scores;
CREATE TRIGGER trg_daily_scores_member_writes_today
  BEFORE INSERT OR UPDATE ON public.daily_scores
  FOR EACH ROW EXECUTE FUNCTION public.daily_scores_member_writes_today();

COMMIT;
