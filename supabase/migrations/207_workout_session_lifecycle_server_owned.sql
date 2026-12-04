-- Migration 207. A workout session's lifecycle is the server's: a client cannot INSERT a
-- completed session, cannot rename the workout a session is for, and the start time, the
-- completion time and the measured duration are the database's.
-- (Scoring integrity, review E's E3 / P4 finding F01 -- the decision-free part.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["207"]. Adds one BEFORE INSERT OR UPDATE trigger; changes no policy.
-- No app change is needed: the app's own writes (below) pass unchanged.
--
-- THE DEFECT (supabase/tests/local/scoring_evidence_205_207_replay.sql, rows W01, W03, W04,
-- W06, W08-W10, W12)
--   workout_sessions has one member write policy, "users manage own sessions" FOR ALL USING
--   (user_id = auth.uid()). Its triggers (terminal status, 120/129; completion notice) fire on
--   UPDATE only. So a member can:
--     * INSERT a session already status 'completed' with any completed_at and duration, no
--       sets, no time spent (P4 F01: the whole of the workout farm is this one INSERT; it also
--       skips the completion notice to the coach, which fires only on UPDATE);
--     * rename a session's workout_id (free text) at will -- each new name is a new
--       'workout_start:{ref}:{day}' / 'workout_complete:{ref}' award key, so ONE completed
--       session pays workout_complete again for every rename, under today's award_points and
--       under the PROV-SCORING-A draft alike;
--     * write completed_at and duration_seconds itself, and rewrite them after completion
--       (back-dating a workout into another week moves the coach's compliance and adherence
--       views and every "this week" count that filters on completed_at);
--     * move started_at, which 108 made the database's ("never by the client").
--
-- THE INTENDED WRITER (read from the code, not invented)
--   workout_session_store.dart is the only app writer:
--     createSession    INSERT { user_id, workout_id, workout_title, workout_snapshot,
--                      status: 'in_progress', elapsed_seconds: 0 } -- started_at not sent (108)
--     completeSession  UPDATE { status: 'completed', completed_at: device now (UTC),
--                      duration_seconds, idle_seconds, calories_burned }
--     abandonSessions  UPDATE { status: 'abandoned' }
--     saveElapsed / acknowledgeWarmup / saveSnapshot / saveCursor  (in-progress fields)
--   No app path renames workout_id, writes started_at, or INSERTs a non-open session. The
--   I-WRK-01 live fixture (wrk01_progression_live_test.dart) INSERTs 'abandoned' sessions as
--   its identity; that stays allowed (an abandoned session never completes, 120).
--
-- THE RULE (signed-in callers only; the service path, auth.uid() NULL, is unchanged)
--   INSERT  status 'completed' is refused (42501). started_at := now(); completed_at := NULL.
--   UPDATE  workout_id is immutable (42501). started_at keeps its stored value.
--           At the one transition in_progress -> completed: completed_at := now(), and
--           duration_seconds := the sent value clamped to [0, seconds since started_at] (a
--           session cannot have lasted longer than it has existed). Every other update keeps
--           the stored completed_at, and once a session is no longer in progress its
--           duration_seconds is frozen too -- so a retried completeSession is a no-op.
--   Unchanged: terminal states (completed/abandoned never re-open), snapshots, set logs (202),
--   the completion notice (it now fires for every client completion: none can bypass it).
--
-- WHAT THIS DOES NOT DECIDE (owner, R-RM3-01 a/b/f): whether a completion needs evidence (a
-- logged set, a minimum duration, a workout the member was actually assigned), caps, and
-- whether workout_complete is once per workout id, per session or per day. A member can still
-- start and finish sessions with fresh free-text workout ids one after another; the server
-- now knows when each started and finished, which is what any such rule will need.
--
-- BEFORE APPLYING (authorized environment, read-only):
--   SELECT count(*) FROM workout_sessions WHERE status = 'completed'
--      AND completed_at IS NOT NULL AND completed_at < started_at;   -- impossible histories
-- Existing rows are not touched or re-checked.
--
-- Reversible: DROP TRIGGER trg_workout_sessions_server_lifecycle ON public.workout_sessions;
--             DROP FUNCTION public.workout_sessions_server_lifecycle();

-- APPLY ORDER (Phase 5 hardening, review R1-3): 215 redefines this trigger function. This file REFUSES
-- to run once 215's body is in place (re-applying it would reopen the NULL-status bypass), and 215
-- refuses to run before this file (it would leave a function no trigger calls).

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (review R1-3): migration 215 redefines this function after this file. Applied
  -- AFTER migration 215, this file would silently put back the older body and undo migration 215's fix.
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname = 'workout_sessions_server_lifecycle'
                AND p.prosrc LIKE '%215: a session always has a status%') THEN
    RAISE EXCEPTION 'migration 207 must not be applied after migration 215: public.workout_sessions_server_lifecycle() already carries 215''s rule';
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

  IF TG_OP = 'INSERT' THEN
    IF NEW.status IS NOT DISTINCT FROM 'completed' THEN
      RAISE EXCEPTION 'a workout is completed by finishing its session, not by inserting one'
        USING ERRCODE = '42501';
    END IF;
    NEW.started_at   := now();
    NEW.completed_at := NULL;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.workout_id IS DISTINCT FROM OLD.workout_id THEN
    RAISE EXCEPTION 'the workout a session is for cannot be changed (session %)', OLD.id
      USING ERRCODE = '42501';
  END IF;
  NEW.started_at := OLD.started_at;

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

DROP TRIGGER IF EXISTS trg_workout_sessions_server_lifecycle ON public.workout_sessions;
CREATE TRIGGER trg_workout_sessions_server_lifecycle
  BEFORE INSERT OR UPDATE ON public.workout_sessions
  FOR EACH ROW EXECUTE FUNCTION public.workout_sessions_server_lifecycle();

COMMENT ON FUNCTION public.workout_sessions_server_lifecycle() IS
  '207: a client cannot insert a completed session or rename a session''s workout; started_at, '
  'completed_at and the completed duration are the server''s (stamped at the one completion).';

COMMIT;
