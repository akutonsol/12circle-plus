-- Migration 224. A challenge participation starts at zero, its progress is a real number, and it is not
-- moved to another challenge or back-dated. (Phase 5 scoring workstream; P4 X03, S-06 support.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["224"].
-- Depends on: 001 (challenge_participants, "users manage own participation" FOR ALL), 222 (whose
--   challenge_complete evidence -- progress at the challenge's target -- this keeps meaningful).
--
-- THE DEFECT (supabase/tests/local/scoring_integrity_220_224_replay.sql, rows J01-J05)
--   A member writes its own participation freely: it joins a challenge already at (or past) the
--   target, sets progress to NaN (numeric NaN sorts above every number, so "progress >= target" is
--   TRUE), negative or Infinity, moves the row to another challenge, and back-dates joined_at.
--   current_progress is readable by every account and ranks the challenge leaderboard.
--
-- THE RULE (decision-free; signed-in callers only, the service path is unchanged):
--   * INSERT: joined_at is the server's now(); a NEW participation starts at progress 0 -- exactly
--     LiveChallengeService.joinChallenge's insert. (An INSERT that will conflict with an existing
--     participation -- updateProgress's upsert -- is let through to the UPDATE rules.)
--   * UPDATE: challenge_id and user_id are fixed (42501); joined_at keeps its value.
--   * CHECK (NOT VALID): current_progress is NULL or a finite number >= 0.
--   NOT decided here (owner, R-RM3-01 / S-05): who measures progress (today the member's own number,
--   via updateProgress, which no screen calls), whether it may exceed the target, freezing after end.
-- Rollback: DROP TRIGGER trg_challenge_participation_integrity ON public.challenge_participants;
--   DROP FUNCTION public.challenge_participation_integrity(); ALTER TABLE public.challenge_participants
--   DROP CONSTRAINT challenge_participants_progress_finite_nonnegative.

BEGIN;

ALTER TABLE public.challenge_participants
  ADD CONSTRAINT challenge_participants_progress_finite_nonnegative CHECK (
    current_progress IS NULL OR (current_progress >= 0 AND current_progress < 'Infinity'::numeric)) NOT VALID;

CREATE OR REPLACE FUNCTION public.challenge_participation_integrity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                                  -- service path (seeds, server jobs): unchanged
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.joined_at := now();
    IF coalesce(NEW.current_progress, 0) <> 0
       AND NOT EXISTS (SELECT 1 FROM public.challenge_participants cp
                        WHERE cp.challenge_id = NEW.challenge_id AND cp.user_id = NEW.user_id) THEN
      RAISE EXCEPTION 'challenge_participants: a challenge is joined at zero progress' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.challenge_id IS DISTINCT FROM OLD.challenge_id OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'challenge_participants: a participation is not moved to another challenge or member'
      USING ERRCODE = '42501';
  END IF;
  NEW.joined_at := OLD.joined_at;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.challenge_participation_integrity() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_challenge_participation_integrity ON public.challenge_participants;
CREATE TRIGGER trg_challenge_participation_integrity
  BEFORE INSERT OR UPDATE ON public.challenge_participants
  FOR EACH ROW EXECUTE FUNCTION public.challenge_participation_integrity();

COMMIT;
