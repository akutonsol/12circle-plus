-- Migration 223. One readability rule for exercises: the base table, its children, the
-- `exercises` view and the non-SEC-R3 engine readers all ask exercise_readable().
-- (Review R3, findings R3-3 (P2), R3-16 (P3), R3-15 (P3, partly); QAX-SEC-06 view half.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["223"]. Depends on 005 (custom_exercises policies), 058
-- (exercise_readable(), the `exercises` view, the nine "read exercise child" policies), 083
-- (`exercises` re-expanded, is_content_editor()), 085/087 (movement_graph, rank_exercises,
-- validate_week), 112 (view grant sweep), 182 (exercise_certifications predicate, same shape).
-- No data change.
--
-- THE DEFECTS (supabase/tests/local/exercise_identity_220_223_replay.sql, rows VW*)
--   R3-3  `exercises` is `select * from custom_exercises` with no WHERE and no security_invoker,
--         so it runs as its owner and custom_exercises RLS never applies: any signed-in member
--         reads every coach's PRIVATE and draft exercises (name, description, notes) through it.
--         182's header said "the existing QAX-SEC-06 fix for `exercises`" -- no such fix was ever
--         a migration (only the simulation supabase/tests/qa_exhaustion/fixsim/QAX-SEC-06.sql).
--   R3-16 custom_exercises lets an active client read its coach's visibility='team' exercises
--         (policy "team read team exercises", 005), but exercise_readable() -- used by the nine
--         child-table policies -- has no team arm: the client sees the row and none of its
--         media, tags, muscles, equipment, substitutions, progressions, modifications.
--   R3-15 rank_exercises, validate_week and movement_graph are SECURITY DEFINER, callable by any
--         signed-in user, and read custom_exercises / `exercises` / movement nodes with no
--         visibility check: another coach's private exercise names come back.
--
-- THE RULES
--   1. exercise_readable(eid) = global+approved OR own (coach_id = auth.uid()) OR admin OR the
--      team arm of 005 verbatim (visibility 'team' and the caller has an ACTIVE relationship with
--      the owner). Same signature, still SECURITY DEFINER, so the nine child policies gain the
--      team arm with no change of their own.
--   2. custom_exercises: the three read-only policies ("all read global exercises", "team read
--      team exercises", "admin read all exercises") become ONE: "read readable exercises" USING
--      (exercise_readable(id)). The union is identical; there is now a single place to change it.
--      "coaches manage own exercises" and "admin moderate exercises" (writes) are unchanged.
--   3. `exercises` keeps `select * from custom_exercises` and gains a WHERE in its BODY (so 112's
--      re-grant sweep cannot undo it -- 182's reasoning): exercise_readable(id) OR
--      is_content_editor() OR current_user NOT IN ('authenticated','anon'). The last arm keeps
--      the service role (enrich-exercise-content / enrich-exercise-intelligence read AND update
--      through this view) and SECURITY DEFINER readers (owner role) seeing every row, as today;
--      a content editor keeps the whole library (Content Management Center stats, review queue:
--      custom_exercise_service.dart exerciseContentStats / reviewQueue).
--   4. rank_exercises returns only readable exercises; validate_week ignores an id the caller
--      cannot read; movement_graph answers an unreadable exercise as an empty graph and drops an
--      edge whose target is an exercise the caller cannot read. Same rule as 3 (content editors
--      and the service path see everything).
--   NOT CHANGED (SEC-R3, report only): score_exercise, build_workout and generate_warmup are on
--   the regenerate_program / materialize_program_week path (generate_workout -> build_workout ->
--   score_exercise / generate_warmup). They also ignore visibility when called directly; see the
--   P5 exercise report.
--
-- Reversible: re-create 005's three read policies and 058's exercise_readable(); re-apply 083's
-- `create or replace view public.exercises as select * from custom_exercises;`; re-apply the
-- 085/087 bodies of rank_exercises, validate_week, movement_graph.

BEGIN;

-- ── 1. The one predicate ────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.exercise_readable(eid uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  select exists (
    select 1 from custom_exercises ce where ce.id = eid and (
      (ce.visibility = 'global' and ce.submission_status = 'approved')
      or ce.coach_id = auth.uid()
      or public.is_admin()
      -- 223: 005's "team read team exercises" arm, verbatim
      or (ce.visibility = 'team' and ce.coach_id in (
            select ccr.coach_id from coach_client_relationships ccr
             where ccr.client_id = auth.uid() and ccr.status = 'active'))));
$$;

-- ── 2. The base table reads through it ──────────────────────────────────────────────────────
DROP POLICY IF EXISTS "all read global exercises" ON public.custom_exercises;
DROP POLICY IF EXISTS "team read team exercises" ON public.custom_exercises;
DROP POLICY IF EXISTS "admin read all exercises" ON public.custom_exercises;
DROP POLICY IF EXISTS "read readable exercises" ON public.custom_exercises;
CREATE POLICY "read readable exercises" ON public.custom_exercises
  FOR SELECT TO authenticated USING (public.exercise_readable(id));

-- ── 3. The view carries the rule in its body ────────────────────────────────────────────────
CREATE OR REPLACE VIEW public.exercises AS
  SELECT * FROM public.custom_exercises
   WHERE public.exercise_readable(id)
      OR public.is_content_editor()
      OR current_user NOT IN ('authenticated', 'anon');

-- ── 4. Engine readers outside SEC-R3 ────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.rank_exercises(p_context jsonb, p_limit integer DEFAULT 10)
RETURNS TABLE(exercise_id uuid, name text, final_score integer, breakdown jsonb)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
  select e.id, e.name,
         (public.score_exercise(e.id, p_context)->>'final_score')::int as final_score,
         public.score_exercise(e.id, p_context) as breakdown
  from custom_exercises e
  join exercise_intelligence ei on ei.exercise_id = e.id
  -- 223: only what the caller may read (content editors and the service path: everything)
  where public.exercise_readable(e.id) or public.is_content_editor() or auth.uid() is null
  order by (public.score_exercise(e.id, p_context)->>'final_score')::int desc nulls last
  limit greatest(1, least(p_limit, 50));
$function$;

CREATE OR REPLACE FUNCTION public.validate_week(p_days jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  n int := coalesce(jsonb_array_length(p_days), 0);
  i int; day jsonb; xid uuid;
  hinge boolean[]; fatigue boolean[];
  v_hinge boolean; v_fat int; v_spinal boolean;
  spinal_days int := 0; viol jsonb := '[]'::jsonb;
  v_all boolean := public.is_content_editor() or auth.uid() is null;   -- 223
begin
  if n = 0 then return jsonb_build_object('days', 0, 'violations', '[]'::jsonb, 'ok', true); end if;
  hinge := array_fill(false, array[n]);
  fatigue := array_fill(false, array[n]);
  for i in 0 .. n - 1 loop
    day := p_days->i; v_hinge := false; v_fat := 0; v_spinal := false;
    for xid in select (jsonb_array_elements_text(day))::uuid loop
      -- 223: an exercise the caller cannot read contributes nothing
      continue when not (v_all or public.exercise_readable(xid));
      if exists (select 1 from exercises e where e.id = xid
                   and lower(coalesce(e.movement_pattern,'')) like '%hinge%') then v_hinge := true; end if;
      v_fat := v_fat + coalesce((select systemic_fatigue from exercise_intelligence where exercise_id = xid), 0);
      if exists (select 1 from exercise_intelligence ei where ei.exercise_id = xid
                   and coalesce((ei.joint_stress->>'lower_back')::int, 0) >= 6)
         or exists (select 1 from exercises e where e.id = xid
                   and (lower(coalesce(e.movement_pattern,'')) like '%hinge%'
                     or lower(coalesce(e.movement_pattern,'')) like '%squat%'))
      then v_spinal := true; end if;
    end loop;
    hinge[i + 1] := v_hinge;
    fatigue[i + 1] := (v_fat >= 14);
    if v_spinal then spinal_days := spinal_days + 1; end if;
  end loop;

  for i in 1 .. n - 1 loop
    if hinge[i] and hinge[i + 1] and fatigue[i] and fatigue[i + 1] then
      viol := viol || jsonb_build_object('rule', 'no back-to-back high-fatigue hinge days',
                        'days', jsonb_build_array(i - 1, i));
    end if;
  end loop;
  if spinal_days > 3 then
    viol := viol || jsonb_build_object('rule', 'max 3 spinal-loading days/week', 'value', spinal_days);
  end if;

  return jsonb_build_object('days', n, 'spinal_days', spinal_days,
    'violations', viol, 'ok', jsonb_array_length(viol) = 0);
end;
$function$;

CREATE OR REPLACE FUNCTION public.movement_graph(p_exercise_id uuid)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
  with v as (
    -- 223: content editors and the service path see everything; others what they may read
    select public.is_content_editor() or auth.uid() is null as see_all),
  n as (
    select id, name from movement_nodes, v
    where node_type = 'exercise' and ref_id = p_exercise_id
      and (v.see_all or public.exercise_readable(p_exercise_id))
    limit 1)
  select jsonb_build_object(
    'exercise_id', p_exercise_id,
    'node', (select name from n),
    'relationships', coalesce((
      select jsonb_agg(jsonb_build_object(
        'relationship', e.relationship, 'to', tn.name, 'to_type', tn.node_type,
        'confidence', e.confidence, 'status', e.status, 'reason', e.reason)
        order by e.relationship)
      from movement_edges e
      join movement_nodes tn on tn.id = e.to_node
      cross join v
      where e.from_node = (select id from n)
        and (v.see_all or tn.node_type <> 'exercise' or tn.ref_id is null
             or public.exercise_readable(tn.ref_id))), '[]'::jsonb)
  );
$function$;

COMMIT;
