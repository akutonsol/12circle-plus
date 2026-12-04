-- Migration 240. "A workout done" is one workout_logs row per workout session, and the server writes it
-- when the session completes. (Phase 5 review R3-8, the decision-free derivation; REVIEW_3 W18 class.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["240"].
-- Depends on: 000/003 (workout_logs, "users manage own workout logs" FOR ALL), 207 + 215 (the session
--   lifecycle is the server's: started_at / completed_at / duration_seconds are stamped by the server,
--   one in-progress session per member), 237 (scoring does not read workout_logs; nothing here pays).
--
-- THE DEFECT (supabase/tests/local/scoring_integrity_235_240_replay.sql, rows WL1-WL7)
--   Finishing a workout is four independent client writes (active_workout_screen.dart _completeWorkout:
--   logWorkout INSERT, completeSession UPDATE, award_points, daily_scores upsert). workout_logs -- what
--   the streak, the weekly count, the totals, insights, the coach's client detail and the admin metric
--   count as "workouts done" -- is a free client INSERT/UPDATE with no link to the server-owned session:
--   a double tap or a retry files the same session twice, a session whose log write failed is never
--   counted, a filed log is rewritten at will (duration 9999), and the duration is whatever the client
--   says.
--
-- THE RULE (the app's own invariant -- "one workout is one workout_logs row", C14-62d-03):
--   * workout_logs.session_id (new, unique when set, ON DELETE SET NULL) names the session it records.
--   * A signed-in member's INSERT is bound by the server to the member's OPEN session (there is at most
--     one, 215): session_id := that session (a client-sent session_id is ignored), completed_at := now(),
--     duration_minutes capped at the session's server-measured minutes so far. A second INSERT for a
--     session that already has its log files nothing (no error, so the app reads it as filed).
--   * With no open session: if the member's latest session is completed, already logged, and has the
--     same title, the INSERT is a retry of that log and files nothing; otherwise the row is accepted
--     unbound, exactly as before (SESSION-LESS LOGS: whether to keep or refuse them is the owner's,
--     SCORING_INTEGRITY_DESIGN item 5 / S-07 -- drafts in supabase/drafts/scoring/).
--   * When a session reaches 'completed' (207's one transition) and has no log yet, the server writes it
--     from the session (title, server duration, calories, completed_at): a failed client log no longer
--     loses the workout. A new build may stop calling logWorkout; old builds keep working.
--   * Members no longer UPDATE workout_logs (no app path does: workout_service.dart only inserts and
--     reads). SELECT and INSERT are unchanged in who may; DELETE of own rows is unchanged (whether a
--     member may erase its own history is NEW-DELETE / REVIEW_3 O4, owner).
--   NOT changed: calories (client-chosen; derive vs clamp is the owner's, REVIEW_3 D10), scoring.
--   Existing rows are not touched (session_id stays NULL for history).
-- Rollback: DROP TRIGGER trg_workout_logs_bind_session ON public.workout_logs; DROP TRIGGER
--   trg_workout_sessions_files_log ON public.workout_sessions; DROP FUNCTION
--   public.workout_logs_bind_session(), public.workout_sessions_files_log(); restore 003's FOR ALL policy;
--   ALTER TABLE public.workout_logs DROP COLUMN session_id.

BEGIN;

DO $dep_c3$
BEGIN
  -- Phase 6 WP3-C3 dependency guard: 240 binds workout logs to sessions whose lifecycle is server-owned only after 207 + 215.
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.workout_sessions') AND tgname = 'trg_workout_sessions_server_lifecycle' AND NOT tgisinternal)
     OR NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = 'workout_sessions_server_lifecycle' AND p.prosrc LIKE '%215: a session always has a status%') THEN
    RAISE EXCEPTION 'migration 240 requires migrations 207, 215 to be applied first';
  END IF;
END
$dep_c3$;

ALTER TABLE public.workout_logs
  ADD COLUMN IF NOT EXISTS session_id uuid REFERENCES public.workout_sessions(id) ON DELETE SET NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_workout_logs_session ON public.workout_logs (session_id)
  WHERE session_id IS NOT NULL;

-- Members: read, file and delete their own logs; never rewrite one.
DROP POLICY IF EXISTS "users manage own workout logs" ON public.workout_logs;
DROP POLICY IF EXISTS "members read own workout logs" ON public.workout_logs;
DROP POLICY IF EXISTS "members file own workout logs" ON public.workout_logs;
DROP POLICY IF EXISTS "members delete own workout logs" ON public.workout_logs;
CREATE POLICY "members read own workout logs" ON public.workout_logs
  FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY "members file own workout logs" ON public.workout_logs
  FOR INSERT TO authenticated WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY "members delete own workout logs" ON public.workout_logs
  FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));
REVOKE UPDATE, TRUNCATE, TRIGGER, REFERENCES ON TABLE public.workout_logs FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.workout_logs_bind_session()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid  uuid := (SELECT auth.uid());
  v_open public.workout_sessions%ROWTYPE;
  v_last public.workout_sessions%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;                                  -- service path, and the server's own log written by
  END IF;                                        -- workout_sessions_files_log (definer): unchanged
  NEW.session_id   := NULL;                      -- the server names the session, never the client
  NEW.completed_at := now();

  SELECT * INTO v_open FROM public.workout_sessions s
   WHERE s.user_id = v_uid AND s.status = 'in_progress'
   ORDER BY s.started_at DESC LIMIT 1;
  IF FOUND THEN
    IF EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = v_open.id) THEN
      RETURN NULL;                               -- this session is already filed: nothing more
    END IF;
    NEW.session_id := v_open.id;
    NEW.duration_minutes := LEAST(GREATEST(coalesce(NEW.duration_minutes, 0), 0),
                                  GREATEST(floor(extract(epoch FROM now() - v_open.started_at) / 60), 0)::int);
    RETURN NEW;
  END IF;

  SELECT * INTO v_last FROM public.workout_sessions s
   WHERE s.user_id = v_uid
   ORDER BY s.started_at DESC LIMIT 1;
  IF FOUND AND v_last.status = 'completed'
     AND v_last.workout_title IS NOT DISTINCT FROM NEW.workout_title
     AND EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = v_last.id) THEN
    RETURN NULL;                                 -- a retry of the log the server already filed
  END IF;
  RETURN NEW;                                    -- session-less log: kept as before (owner: S-07)
END
$function$;
REVOKE ALL ON FUNCTION public.workout_logs_bind_session() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_workout_logs_bind_session ON public.workout_logs;
CREATE TRIGGER trg_workout_logs_bind_session
  BEFORE INSERT ON public.workout_logs
  FOR EACH ROW EXECUTE FUNCTION public.workout_logs_bind_session();

CREATE OR REPLACE FUNCTION public.workout_sessions_files_log()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF NEW.status IS DISTINCT FROM 'completed' OR OLD.status IS NOT DISTINCT FROM 'completed' THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.workout_logs (user_id, workout_title, duration_minutes, calories_burned, category,
                                   notes, completed_at, session_id)
  SELECT NEW.user_id,
         coalesce(NEW.workout_title, NEW.workout_name),
         GREATEST(coalesce(NEW.duration_seconds, 0), 0) / 60,
         coalesce(NEW.calories_burned, 0),
         coalesce(nullif(NEW.workout_snapshot ->> 'category', ''), 'Strength'),
         '',
         coalesce(NEW.completed_at, now()),
         NEW.id
   WHERE NOT EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = NEW.id)
  ON CONFLICT (session_id) WHERE session_id IS NOT NULL DO NOTHING;
  RETURN NULL;
END
$function$;
REVOKE ALL ON FUNCTION public.workout_sessions_files_log() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_workout_sessions_files_log ON public.workout_sessions;
CREATE TRIGGER trg_workout_sessions_files_log
  AFTER UPDATE OF status ON public.workout_sessions
  FOR EACH ROW EXECUTE FUNCTION public.workout_sessions_files_log();

COMMIT;
