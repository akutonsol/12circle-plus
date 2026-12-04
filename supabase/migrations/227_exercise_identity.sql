-- Migration 227. A stable exercise key in set logs, personal records and prescriptions.
-- (OD-34 foundation, decision-independent part; REPORT_APP §7 / D-APP-6.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["227"]. Depends on 063 (seed_exercise / custom_exercises library),
-- 104 (workout_set_logs.completed), 119 (_plan_day_exercises, the canonical prescription
-- contract and trg_program_workouts_canonicalize), 190 + 209 (detect_pr_on_set_log: confirmed sets
-- only; 209's server-template coach notice, R2-2 -- kept verbatim here on Phase 5 integration). Additive: one nullable column, functions, two triggers, two partial indexes, and a
-- backfill that only fills NULLs. No existing value is rewritten; no id changes.
--
-- THE DEFECT (supabase/tests/local/exercise_identity_227_230_replay.sql, rows ID*, PR*, PX*)
--   Every reference to an exercise outside the library is its NAME:
--   * workout_set_logs.exercise_id is untyped text holding a library uuid, a bundled Dart id
--     ('ch1') or the prescription's instance id ('ex-bench-press-0') -- whatever the app's
--     Exercise.id fell back to -- so nothing can join it to the library;
--   * detect_pr_on_set_log (190) finds the prior best BY exercise_name, so "Push Up" and
--     "Push-Up" are two exercises with two records, and the PR-tracking flag lookup takes
--     `limit 1` of a case-insensitive name match;
--   * the plan generator (_plan_day_exercises, 119) emits 30 hard-coded names and no id;
--   * prescriptions (program_workouts.exercises) carry `exercise_id` in the contract but no
--     writer fills it (the coach builder is free text).
--
-- THE KEY
--   Within one environment the stable key is custom_exercises.id (uuid). It is what the new
--   typed column workout_set_logs.library_exercise_id and the prescription field `exercise_id`
--   carry. Across environments ids differ (gen_random_uuid() in the seeds); the portable key for
--   a platform row is its slug, made unique by migration 229 (separate, refuses on duplicates).
--   Deterministic seed ids are a VARIANT (docs/proposals/exercise_deterministic_ids_variant.sql)
--   because they rewrite ids, which needs an owner decision (OD-34).
--
-- THE RESOLVER  exercise_name_resolution(name) / resolve_library_exercise(name)
--   Candidates: the client-visible library (visibility = 'global' AND submission_status =
--   'approved' -- the predicate of the "all read global exercises" policy). Tier 1: exact match
--   after trim + lower(). Tier 2 (only when tier 1 finds nothing): the same normalisation the
--   app uses (library_match.dart normalizeExerciseName: lower-case, every non [a-z0-9] removed,
--   so "Push Up" = "Push-Up"). A tier that finds MORE than one row is AMBIGUOUS and resolves to
--   NULL; it never falls through to a looser tier. Nothing fuzzier: "Bench Press" does not become
--   "Barbell Bench Press".
--
-- THE RULES
--   1. workout_set_logs.library_exercise_id uuid NULL, FK custom_exercises ON DELETE SET NULL.
--      BEFORE INSERT/UPDATE trigger: a key the writer sends is kept (the FK checks it exists);
--      otherwise exercise_id when it is a library uuid; otherwise the resolver on exercise_name.
--      The app keeps writing exactly what it writes today, so a client older than this
--      migration, or a database without it, still works.
--   2. detect_pr_on_set_log: a keyed set is compared with the user's confirmed sets of the same
--      key PLUS their unkeyed sets of the same name (legacy rows), a max over a union, so nothing
--      is counted twice; an unkeyed set is compared by name exactly as before. The PR-tracking
--      flag is read from the keyed row when there is one. An UPDATE that changes neither
--      weight_kg nor completed is not a performance and announces nothing (this is also what
--      keeps the backfill below, and an ON DELETE SET NULL cascade, from re-announcing records).
--      The notification's data gains `exercise_id` (additive).
--   3. program_workouts.exercises: a BEFORE INSERT/UPDATE OF exercises trigger (fires after
--      trg_program_workouts_canonicalize: triggers fire in name order) fills `exercise_id` for an
--      element that has none, from the resolver. An element that already carries an exercise_id
--      is never touched; an unresolved name stays without one.
--   4. _plan_day_exercises emits `exercise_id` for the names that resolve (20 of 30 on the seeded
--      library; the 10 that do not are content gaps for the owner -- no library row is invented).
--   5. Backfill: set logs and prescriptions with no key get one where the resolver is certain;
--      ambiguous/unmatched rows stay NULL and are counted (RAISE NOTICE, and
--      exercise_identity_coverage() for an admin).
--
-- Reversible:
--   DROP TRIGGER trg_workout_set_logs_library_key ON public.workout_set_logs;
--   DROP TRIGGER trg_program_workouts_library_keys ON public.program_workouts;
--   ALTER TABLE public.workout_set_logs DROP COLUMN library_exercise_id;
--   re-run 209's CREATE OR REPLACE FUNCTION public.detect_pr_on_set_log statement ALONE (not the 209
--   file, which refuses once this body is live -- IR-6; and not 190's body, which would put back the
--   member-typed exercise name in the coach notice) and 119's _plan_day_exercises; DROP the new functions.
--   Prescription elements keep the exercise_id they were given (harmless: the contract allows it).

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (integration review IR-6): this file redefines a function migration 209
  -- (pending) defines or changes; applied before 209 it would restate rules on the wrong base.
  IF NOT (EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = 'detect_pr_on_set_log' AND p.prosrc LIKE '%hit a new PR: %')) THEN
    RAISE EXCEPTION 'migration 227 requires migration 209 (detect_pr_on_set_log with 209''s server-template coach notice) to be applied first';
  END IF;
END
$order$;

-- ── 1. Name normalisation + the resolver ────────────────────────────────────────────────────

-- The app's normalisation (library_match.dart normalizeExerciseName), in SQL.
CREATE OR REPLACE FUNCTION public.exercise_name_key(p_name text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT regexp_replace(lower(coalesce(p_name, '')), '[^a-z0-9]', '', 'g');
$$;

CREATE INDEX IF NOT EXISTS idx_cx_library_name_exact
  ON public.custom_exercises (lower(btrim(name)))
  WHERE visibility = 'global' AND submission_status = 'approved';
CREATE INDEX IF NOT EXISTS idx_cx_library_name_key
  ON public.custom_exercises (public.exercise_name_key(name))
  WHERE visibility = 'global' AND submission_status = 'approved';

-- match: 'exact' | 'normalised' | 'ambiguous_exact' | 'ambiguous_normalised' | 'none'
CREATE OR REPLACE FUNCTION public.exercise_name_resolution(p_name text)
RETURNS TABLE (exercise_id uuid, match text, candidates int)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_ids uuid[];
BEGIN
  IF p_name IS NULL OR btrim(p_name) = '' THEN
    RETURN QUERY SELECT NULL::uuid, 'none'::text, 0; RETURN;
  END IF;
  SELECT array_agg(ce.id) INTO v_ids FROM custom_exercises ce
   WHERE ce.visibility = 'global' AND ce.submission_status = 'approved'
     AND lower(btrim(ce.name)) = lower(btrim(p_name));
  IF coalesce(cardinality(v_ids), 0) = 1 THEN
    RETURN QUERY SELECT v_ids[1], 'exact'::text, 1; RETURN;
  ELSIF coalesce(cardinality(v_ids), 0) > 1 THEN
    RETURN QUERY SELECT NULL::uuid, 'ambiguous_exact'::text, cardinality(v_ids); RETURN;
  END IF;
  IF public.exercise_name_key(p_name) = '' THEN
    RETURN QUERY SELECT NULL::uuid, 'none'::text, 0; RETURN;
  END IF;
  SELECT array_agg(ce.id) INTO v_ids FROM custom_exercises ce
   WHERE ce.visibility = 'global' AND ce.submission_status = 'approved'
     AND public.exercise_name_key(ce.name) = public.exercise_name_key(p_name);
  IF coalesce(cardinality(v_ids), 0) = 1 THEN
    RETURN QUERY SELECT v_ids[1], 'normalised'::text, 1; RETURN;
  ELSIF coalesce(cardinality(v_ids), 0) > 1 THEN
    RETURN QUERY SELECT NULL::uuid, 'ambiguous_normalised'::text, cardinality(v_ids); RETURN;
  END IF;
  RETURN QUERY SELECT NULL::uuid, 'none'::text, 0;
END;
$function$;

CREATE OR REPLACE FUNCTION public.resolve_library_exercise(p_name text)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT r.exercise_id FROM public.exercise_name_resolution(p_name) r;
$$;

-- A reference (`exercise_id` as the app/prescription carries it, any text) plus the name: the
-- reference when it is the id of a library row, else the name's resolution.
CREATE OR REPLACE FUNCTION public.resolve_library_exercise_ref(p_ref text, p_name text)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_id uuid;
BEGIN
  IF p_ref IS NOT NULL
     AND btrim(p_ref) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT ce.id INTO v_id FROM custom_exercises ce WHERE ce.id = btrim(p_ref)::uuid;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;
  RETURN public.resolve_library_exercise(p_name);
END;
$function$;

REVOKE ALL ON FUNCTION public.exercise_name_resolution(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.resolve_library_exercise(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.resolve_library_exercise_ref(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_name_resolution(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resolve_library_exercise(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resolve_library_exercise_ref(text, text) TO authenticated, service_role;

-- ── 2. The typed key on set logs ────────────────────────────────────────────────────────────

ALTER TABLE public.workout_set_logs
  ADD COLUMN IF NOT EXISTS library_exercise_id uuid
  REFERENCES public.custom_exercises(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS workout_set_logs_user_library_idx
  ON public.workout_set_logs (user_id, library_exercise_id)
  WHERE library_exercise_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.workout_set_logs_library_key()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
BEGIN
  -- A key the writer chose is kept (the foreign key says whether it exists).
  IF NEW.library_exercise_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.library_exercise_id IS DISTINCT FROM OLD.library_exercise_id) THEN
    RETURN NEW;
  END IF;
  -- An update that does not touch what the row names keeps the key it has.
  IF TG_OP = 'UPDATE'
     AND NEW.exercise_name IS NOT DISTINCT FROM OLD.exercise_name
     AND NEW.exercise_id IS NOT DISTINCT FROM OLD.exercise_id THEN
    RETURN NEW;
  END IF;
  NEW.library_exercise_id := public.resolve_library_exercise_ref(NEW.exercise_id, NEW.exercise_name);
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_workout_set_logs_library_key ON public.workout_set_logs;
CREATE TRIGGER trg_workout_set_logs_library_key
  BEFORE INSERT OR UPDATE OF exercise_name, exercise_id, library_exercise_id
  ON public.workout_set_logs
  FOR EACH ROW EXECUTE FUNCTION public.workout_set_logs_library_key();
REVOKE ALL ON FUNCTION public.workout_set_logs_library_key() FROM PUBLIC, anon, authenticated;

-- ── 3. Personal records by key (209's body; changes marked 227) ─────────────────────────────

CREATE OR REPLACE FUNCTION public.detect_pr_on_set_log()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
declare
  v_prior numeric; v_coach uuid; v_name text; v_recent int; v_supports boolean;
begin
  if NEW.weight_kg is null or NEW.weight_kg <= 0 then return NEW; end if;
  -- Migration 190: an unconfirmed set is not a performance.
  if NEW.completed is false then return NEW; end if;
  -- Migration 227: an update that changes neither the load nor the confirmation is not a new
  -- performance (a re-save, a key backfill, an ON DELETE SET NULL cascade).
  if TG_OP = 'UPDATE' and NEW.weight_kg is not distinct from OLD.weight_kg
     and NEW.completed is not distinct from OLD.completed then
    return NEW;
  end if;
  -- Respect the exercise's PR-tracking flag: the keyed library row (227), else an exact
  -- library name match as before; only a flag set to false suppresses PR detection.
  if NEW.library_exercise_id is not null then
    select supports_pr_tracking into v_supports from custom_exercises
     where id = NEW.library_exercise_id;
  else
    select supports_pr_tracking into v_supports from custom_exercises
     where lower(name) = lower(NEW.exercise_name) and visibility = 'global'
       and submission_status = 'approved' limit 1;
  end if;
  if v_supports is false then return NEW; end if;
  if NEW.library_exercise_id is not null then
    -- 227: the same exercise by key, plus legacy rows that only name it.
    select max(weight_kg) into v_prior from workout_set_logs
     where user_id = NEW.user_id and id <> NEW.id and completed is not false
       and (library_exercise_id = NEW.library_exercise_id
            or (library_exercise_id is null and exercise_name = NEW.exercise_name));
  else
    select max(weight_kg) into v_prior from workout_set_logs
     where user_id = NEW.user_id and exercise_name = NEW.exercise_name and id <> NEW.id
       and completed is not false;               -- migration 190: confirmed sets only
  end if;
  if v_prior is null or v_prior <= 0 or NEW.weight_kg <= v_prior then return NEW; end if;
  select count(*) into v_recent from notifications
   where recipient_id = NEW.user_id and type = 'pr_achieved'
     and data->>'exercise' = NEW.exercise_name and created_at > now() - interval '2 hours';
  if v_recent > 0 then return NEW; end if;
  select nullif(trim(coalesce(first_name,'') || ' ' || coalesce(last_name,'')), '') into v_name
    from user_profiles where id = NEW.user_id;
  insert into notifications (recipient_id, type, title, body, data, read)
  values (NEW.user_id, 'pr_achieved', 'New Personal Record! 🎉',
          'You hit a new PR on ' || NEW.exercise_name || ': ' ||
          trim(to_char(NEW.weight_kg, 'FM999990.0')) || ' kg.',
          jsonb_build_object('exercise', NEW.exercise_name, 'weight_kg', NEW.weight_kg,
                             'exercise_id', NEW.library_exercise_id), false);
  select coach_id into v_coach from coach_client_relationships
   where client_id = NEW.user_id and status = 'active'
   order by activated_at desc nulls last limit 1;
  if v_coach is not null then
    insert into notifications (recipient_id, type, title, body, data, read)
    values (v_coach, 'pr_achieved', 'Client PR 🎉',
            -- 209 (Phase 5 R2-2), kept on integration: not NEW.exercise_name, which is the
            -- member's to write -- the coach-bound text is a server template.
            coalesce(v_name, 'Your client') || ' hit a new PR: ' ||
            trim(to_char(NEW.weight_kg, 'FM999990.0')) || ' kg.',
            jsonb_build_object('client_id', NEW.user_id, 'exercise', NEW.exercise_name,
                               'weight_kg', NEW.weight_kg,
                               'exercise_id', NEW.library_exercise_id), false);
  end if;
  return NEW;
end;
$$;

REVOKE ALL ON FUNCTION public.detect_pr_on_set_log() FROM PUBLIC, anon, authenticated;

-- ── 4. Prescriptions carry the key ──────────────────────────────────────────────────────────

-- Each element without an exercise_id gets the resolver's answer, when there is one. An element
-- that has an exercise_id (whatever it is) is left exactly as it is.
CREATE OR REPLACE FUNCTION public.exercise_prescriptions_with_keys(arr jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $function$
DECLARE
  e jsonb; out_arr jsonb := '[]'::jsonb; v_id uuid; changed boolean := false;
BEGIN
  IF arr IS NULL OR jsonb_typeof(arr) <> 'array' THEN RETURN arr; END IF;
  FOR e IN SELECT x FROM jsonb_array_elements(arr) WITH ORDINALITY AS t(x, o) ORDER BY o LOOP
    IF jsonb_typeof(e) = 'object'
       AND nullif(btrim(coalesce(e->>'exercise_id', '')), '') IS NULL THEN
      v_id := public.resolve_library_exercise(e->>'name');
      IF v_id IS NOT NULL THEN
        e := e || jsonb_build_object('exercise_id', v_id::text);
        changed := true;
      END IF;
    END IF;
    out_arr := out_arr || jsonb_build_array(e);
  END LOOP;
  IF NOT changed THEN RETURN arr; END IF;
  RETURN out_arr;
END;
$function$;
REVOKE ALL ON FUNCTION public.exercise_prescriptions_with_keys(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_prescriptions_with_keys(jsonb) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.program_workouts_library_keys()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
BEGIN
  NEW.exercises := public.exercise_prescriptions_with_keys(NEW.exercises);
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.program_workouts_library_keys() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_program_workouts_library_keys ON public.program_workouts;
CREATE TRIGGER trg_program_workouts_library_keys
  BEFORE INSERT OR UPDATE OF exercises ON public.program_workouts
  FOR EACH ROW EXECUTE FUNCTION public.program_workouts_library_keys();

-- ── 5. The plan generator carries the key (119's body + exercise_id; STABLE: it reads) ──────

CREATE OR REPLACE FUNCTION public._plan_day_exercises(
  focus text, is_home boolean, p_reps int, p_rest int)
RETURNS jsonb LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'exercise_instance_id',
             'ex-' || btrim(regexp_replace(lower(x.ex), '[^a-z0-9]+', '-', 'g'), '-')
               || '-' || (x.ord - 1),
           'name', x.ex,
           -- 227: the library row when the name resolves; NULL for a name the library lacks.
           'exercise_id', public.resolve_library_exercise(x.ex)::text,
           'position', (x.ord - 1)::int,
           'sets', 3,
           'reps', p_reps,
           'weight_kg', null,
           'rest_seconds', p_rest,
           'rpe', null,
           'tempo', null,
           'duration_seconds', null,
           'notes', null
         ) ORDER BY x.ord), '[]'::jsonb)
  FROM unnest(case
    when focus='full_body' and is_home then array['Goblet Squat','Push-Up','Inverted Row','Pike Push-Up','Plank']
    when focus='full_body'             then array['Barbell Squat','Bench Press','Bent-Over Row','Overhead Press','Plank']
    when focus='upper' and is_home     then array['Push-Up','Inverted Row','Pike Push-Up','Band Row','Bicep Curl','Dip']
    when focus='upper'                 then array['Bench Press','Bent-Over Row','Overhead Press','Lat Pulldown','Bicep Curl','Tricep Pushdown']
    when focus='lower' and is_home     then array['Goblet Squat','Single-Leg RDL','Walking Lunge','Glute Bridge','Calf Raise']
    when focus='lower'                 then array['Back Squat','Romanian Deadlift','Leg Press','Leg Curl','Standing Calf Raise']
    when focus='push' and is_home      then array['Push-Up','Pike Push-Up','Decline Push-Up','Lateral Raise','Dip']
    when focus='push'                  then array['Bench Press','Overhead Press','Incline DB Press','Lateral Raise','Tricep Pushdown']
    when focus='pull' and is_home      then array['Pull-Up','Inverted Row','Band Row','Face Pull','Bicep Curl']
    when focus='pull'                  then array['Deadlift','Pull-Up','Bent-Over Row','Face Pull','Bicep Curl']
    when focus='legs' and is_home      then array['Goblet Squat','Single-Leg RDL','Walking Lunge','Glute Bridge','Calf Raise']
    when focus='legs'                  then array['Back Squat','Romanian Deadlift','Leg Press','Leg Curl','Standing Calf Raise']
    else array['Push-Up','Bodyweight Squat','Plank']
  end) WITH ORDINALITY AS x(ex, ord);
$$;

-- ── 6. Coverage (admin / service only) ──────────────────────────────────────────────────────

-- How many references carry the key, and why the others do not. Rows: (source, state, n) with
-- source 'set_logs' | 'prescriptions' and state 'keyed' or the resolver's match class.
CREATE OR REPLACE FUNCTION public.exercise_identity_coverage()
RETURNS TABLE (source text, state text, n bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_admin() THEN
    RAISE EXCEPTION 'exercise_identity_coverage: admin only' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT 'set_logs'::text,
           CASE WHEN l.library_exercise_id IS NOT NULL THEN 'keyed'
                ELSE (SELECT r.match FROM public.exercise_name_resolution(l.exercise_name) r) END,
           count(*)
      FROM workout_set_logs l GROUP BY 1, 2
    UNION ALL
    SELECT 'prescriptions'::text,
           CASE WHEN nullif(btrim(coalesce(e->>'exercise_id', '')), '') IS NOT NULL THEN 'keyed'
                ELSE (SELECT r.match FROM public.exercise_name_resolution(e->>'name') r) END,
           count(*)
      FROM program_workouts pw, jsonb_array_elements(
             CASE WHEN jsonb_typeof(pw.exercises) = 'array' THEN pw.exercises ELSE '[]'::jsonb END) e
     GROUP BY 1, 2
    ORDER BY 1, 2;
END;
$function$;
REVOKE ALL ON FUNCTION public.exercise_identity_coverage() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_identity_coverage() TO authenticated, service_role;

-- ── 7. Backfill (fills NULLs only; counted) ─────────────────────────────────────────────────

DO $backfill$
DECLARE
  v_logs int; v_pw int; r record;
BEGIN
  UPDATE public.workout_set_logs l
     SET library_exercise_id = public.resolve_library_exercise_ref(l.exercise_id, l.exercise_name)
   WHERE l.library_exercise_id IS NULL
     AND public.resolve_library_exercise_ref(l.exercise_id, l.exercise_name) IS NOT NULL;
  GET DIAGNOSTICS v_logs = ROW_COUNT;

  UPDATE public.program_workouts pw
     SET exercises = public.exercise_prescriptions_with_keys(pw.exercises)
   WHERE public.exercise_prescriptions_with_keys(pw.exercises) IS DISTINCT FROM pw.exercises;
  GET DIAGNOSTICS v_pw = ROW_COUNT;

  RAISE NOTICE '227 backfill: % set log rows keyed, % program_workouts rows given keys', v_logs, v_pw;
  FOR r IN SELECT * FROM public.exercise_identity_coverage() LOOP
    RAISE NOTICE '227 coverage: % % = %', r.source, r.state, r.n;
  END LOOP;
END
$backfill$;

COMMIT;
