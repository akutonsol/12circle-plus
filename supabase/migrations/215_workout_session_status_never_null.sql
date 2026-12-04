-- Migration 215. A member cannot route a workout session around 207 through a NULL status.
-- (Scoring review 3, R3-D4.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["215"]. Redefines 207's trigger function
-- public.workout_sessions_server_lifecycle() IN FULL (every 207 rule kept). No trigger, policy,
-- grant, constraint or data change.
--
-- THE DEFECT (supabase/tests/local/followups_211_217_replay.sql, rows W15-W17)
--   workout_sessions.status is nullable and 120's CHECK workout_sessions_status_known is NOT
--   VALID -- and a CHECK passes NULL anyway. 207's rules key on 'completed' / 'in_progress', so:
--     INSERT { status: NULL, duration_seconds: 86400 }        -- not 'completed': allowed
--     UPDATE  status NULL -> 'completed'                      -- OLD is not 'in_progress', so
--             207's ELSE branch keeps completed_at (NULL) and the duration (86400), and 120's
--             terminal-status trigger only guards completed/abandoned
--   leaves a COMPLETED session with the client's own duration, no completed_at and no time spent
--   -- exactly what 207 exists to stop. A member's INSERT also kept any duration_seconds it sent.
--
-- THE INTENDED WRITER (unchanged from 207's header): workout_session_store.dart createSession
--   inserts status 'in_progress' with no duration; completeSession moves in_progress ->
--   completed; abandonSessions -> 'abandoned'. The I-WRK-01 fixture inserts 'abandoned'. No app
--   path writes a NULL status or a duration at INSERT.
--
-- THE RULE (signed-in callers only; the service path, auth.uid() NULL, is unchanged)
--   * INSERT or UPDATE with status NULL: refused 42501.
--   * INSERT: duration_seconds := 0 (as started_at := now() and completed_at := NULL, 207).
--   * UPDATE: a change INTO 'completed' is allowed only from 'in_progress' (42501 otherwise); a
--     completed session re-sent as completed is still 207's no-op.
--   * Everything else exactly as 207.
--
-- NOT DONE HERE, deliberately: `ALTER COLUMN status SET NOT NULL` / `VALIDATE CONSTRAINT
-- workout_sessions_status_known`. Both need a read of live data first (rows with a NULL or
-- unknown status would make them fail to apply):
--   SELECT count(*) FROM workout_sessions WHERE status IS NULL
--      OR status NOT IN ('in_progress','completed','abandoned');
--
-- APPLY ORDER (Phase 5 hardening, review R1-3): this file redefines 207's trigger function and adds
-- no trigger, so on a database without 207 it would leave a function nothing calls. It REFUSES unless
-- 207's trigger trg_workout_sessions_server_lifecycle is present and enabled; 207 refuses once this
-- body is live (re-applying it would reopen the NULL-status bypass).
--
-- Reversible: re-run 207's CREATE OR REPLACE FUNCTION public.workout_sessions_server_lifecycle()
-- (that statement alone: 207's order guard refuses while this body is live).

BEGIN;

DO $order$
BEGIN
  IF to_regprocedure('public.workout_sessions_server_lifecycle()') IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_trigger
                     WHERE tgrelid = 'public.workout_sessions'::regclass
                       AND tgname = 'trg_workout_sessions_server_lifecycle' AND NOT tgisinternal
                       AND tgenabled IN ('O', 'A')) THEN
    RAISE EXCEPTION 'migration 215 requires migration 207 (trg_workout_sessions_server_lifecycle) to be applied first';
  END IF;
END
$order$;

CREATE OR REPLACE FUNCTION public.workout_sessions_server_lifecycle()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                      -- internal / service-role path
  END IF;

  -- 215: a session always has a status a rule below can read.
  IF NEW.status IS NULL THEN
    RAISE EXCEPTION 'a workout session needs a status'
      USING ERRCODE = '42501';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status IS NOT DISTINCT FROM 'completed' THEN
      RAISE EXCEPTION 'a workout is completed by finishing its session, not by inserting one'
        USING ERRCODE = '42501';
    END IF;
    NEW.started_at       := now();
    NEW.completed_at     := NULL;
    NEW.duration_seconds := 0;        -- 215: nothing has been measured yet
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.workout_id IS DISTINCT FROM OLD.workout_id THEN
    RAISE EXCEPTION 'the workout a session is for cannot be changed (session %)', OLD.id
      USING ERRCODE = '42501';
  END IF;
  NEW.started_at := OLD.started_at;

  -- 215: the one way into 'completed' is finishing a session that is in progress.
  IF NEW.status = 'completed'
     AND OLD.status IS DISTINCT FROM 'completed'
     AND OLD.status IS DISTINCT FROM 'in_progress' THEN
    RAISE EXCEPTION 'only a session in progress can be completed (session %)', OLD.id
      USING ERRCODE = '42501';
  END IF;

  IF OLD.status IS NOT DISTINCT FROM 'in_progress' AND NEW.status IS NOT DISTINCT FROM 'completed' THEN
    NEW.completed_at     := now();
    NEW.duration_seconds := LEAST(GREATEST(COALESCE(NEW.duration_seconds, 0), 0),
                                  GREATEST(floor(extract(epoch FROM now() - OLD.started_at)), 0)::int);
  ELSE
    NEW.completed_at := OLD.completed_at;
    IF OLD.status IS DISTINCT FROM 'in_progress' THEN
      NEW.duration_seconds := OLD.duration_seconds;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.workout_sessions_server_lifecycle() FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.workout_sessions_server_lifecycle() IS
  '207 + 215: a client cannot insert a completed session, write a NULL status, or complete a '
  'session that is not in progress, nor rename a session''s workout; started_at, completed_at and '
  'the duration are the server''s (0 at insert, stamped at the one completion).';

COMMIT;
