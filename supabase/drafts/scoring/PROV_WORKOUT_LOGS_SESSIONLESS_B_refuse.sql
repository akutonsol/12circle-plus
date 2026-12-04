-- PROVISIONAL "PROV-WORKOUT-LOGS-SESSIONLESS-B" -- a DRAFT, NOT a migration, NOT applied. Phase 5 scoring
-- workstream. OWNER DECISION S-07 / SCORING_INTEGRITY_DESIGN item 5 IS NOT MADE: one of two variants.
--   Variant A (= migration 240 as written): a signed-in member's workout_logs row with no open session is
--     kept, unbound (session_id NULL), exactly as before. Fabricated "workouts done" stay possible for a
--     member who never opens a session (streak, weekly count, totals, admin metric); no points ride on it
--     after 237.
--   Variant B (this file): such a row is refused (42501). Every current-build finish has an open session
--     (active_workout_screen.dart _completeWorkout returns unless _sessionOpened), so the current app is
--     unaffected; an OLD build (origin/main) whose session failed to open loses that one log (its points
--     are already refused by 237). Apply only after the min-build gate (236) retires such builds, or
--     accept that loss.
-- Built on 240: redefines public.workout_logs_bind_session() (same trigger); only the last branch differs.
-- Reversible: re-run 240's CREATE OR REPLACE FUNCTION public.workout_logs_bind_session().
BEGIN;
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
    RETURN NEW;
  END IF;
  NEW.session_id   := NULL;
  NEW.completed_at := now();
  SELECT * INTO v_open FROM public.workout_sessions s
   WHERE s.user_id = v_uid AND s.status = 'in_progress'
   ORDER BY s.started_at DESC LIMIT 1;
  IF FOUND THEN
    IF EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = v_open.id) THEN
      RETURN NULL;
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
    RETURN NULL;
  END IF;
  -- VARIANT B: a workout is filed through its session, never on its own.
  RAISE EXCEPTION 'workout_logs: a workout is filed for an open workout session' USING ERRCODE = '42501';
END
$function$;
COMMIT;
