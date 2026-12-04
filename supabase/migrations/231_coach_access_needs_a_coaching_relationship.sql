-- Migration 231. A coach reaches a client's data only through a coaching relationship: a coach that
-- never coached the client reads none of it, and only the ACTIVE coach writes any of it.
-- (Phase 5 WS3 client-authored data access audit; review 1 F5 decision-free half; OD-42 hinge.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["231"]. Policy, function and trigger changes only; no data change.
--
-- DEPENDS ON (by number): 096 communication engine (communications, create_weekly_review,
--   send/update_communication), 094/117 weekly_feedback + its integrity trigger, 095 predictions,
--   100 workout_feedback policy, 113 relationship policies, 189 (send/update_communication bodies),
--   203 relationship status transitions (parties never write 'suspended'; the client's end is
--   server-stamped). Independent of 204-219.
--
-- THE DEFECTS (supabase/tests/local/client_data_access_231_replay.sql; on 000-219 111 rows FAIL)
--   D1  Eleven read arms are keyed on the row's coach column (or on program authorship) ALONE:
--       action_items, client_habits, client_nutrition_plans, client_schedules,
--       coach_video_responses, coaching_calls, communications, goals, workout_feedback,
--       workout_program_assignments, weekly_feedback (program author), predictions (program
--       author). A coach that NEVER coached the client -- no relationship, a pending request it
--       never accepted, one it rejected -- reads every such row the client keyed to it (the
--       schedule chosen before payment, client_schedules via package_service.saveSchedule; the
--       feedback, goals and notes the client wrote).
--   D2  Writes by a coach that is not the active coach:
--       * goals "coach updates client goals" is USING (coach_id = auth.uid()) with no relationship
--         check: an ended, suspended, rejected or never-related coach edits the client's goal.
--         With no WITH CHECK it also lets ANY account -- a client account included -- re-home a
--         goal into another user's account (G01: create your own goal naming yourself as coach,
--         then UPDATE client_id = victim).
--       * weekly_feedback insert/update: the program's author writes feedback rows (and its
--         coach_note) about ANY subject, related or not, ended or not (WF01; the app's upsert
--         shape, coach_program_service.dart:110, resolves the subject from the assignment, which
--         stays 'active' after the relationship ends).
--       * send_communication / update_communication: a coach keeps editing and SENDING a review
--         draft to a client after the end / suspension, or with no relationship at all.
--   D4  create_weekly_review addresses the draft to the coach of the PROGRAM passed in, not to an
--       entitled coach: the active coach running a review on the client's old program (authored by
--       the former coach) hands the new brief -- name, recovery, pain, predictions -- to the former
--       coach (CR01/CR02), and the coach who built it cannot see it (CR03).
--
-- THE RULE (decision-free; every variant of OD-42 agrees):
--   * public.has_coached(client): the caller is the client itself, or holds a relationship with
--     the client that reached the coaching stage: 'active', 'suspended' or 'cancelled'.
--     Every keyed read arm above now also requires has_coached(<the row's client>).
--     -> P (pending), Q (coach-initiated pending), R (rejected) and N (none) read nothing.
--   * Every coach WRITE requires is_active_coach_of(client) (goals update; weekly_feedback
--     insert/update by the program author; send/update_communication), and goals' client_id never
--     changes on UPDATE, and a goal's coach_id changes only by its client.
--   * create_weekly_review addresses the draft to: the program's author if that is the subject or
--     an active coach of the subject; else the caller if the caller is; else it refuses (42501).
--
-- WHAT IS LEFT TO THE OWNER (OD-42). has_coached() deliberately keeps 'suspended' and 'cancelled'
-- (today's behaviour for those states: the ex-coach keeps READING rows keyed to it, as history).
-- It is the single hinge: the drafts in supabase/proposed/od42/ redefine only this function
--   V1 history read-only = this body (no draft needed);
--   V2 no access after end or suspension  = status 'active' only.
-- Financial rows (payments, subscriptions, client_session_credits) stay readable by the coach they
-- name in every variant (accounting); they are not changed here.
--
-- KNOWN RESIDUAL (reported, not decided). A 'cancelled' row with activated_by NULL is either a
-- request withdrawn before it was ever active (W in the harness) or a relationship ended before
-- migration 193 began recording activated_by. The two cannot be told apart from the row, so both
-- keep the keyed read (INFO rows W in the harness). activated_at is party-writable and is
-- deliberately NOT used as evidence.
--
-- APP CONTRACT. Unchanged for every screen: the coach's screens read keyed rows of clients they
-- coach (active), and write only for active clients (the harness POS rows are the app's shapes).
-- A former coach's update/send of a review draft now raises 42501 (the app already shows the
-- failure: coach_program_service.dart sendCommunication / updateCommunication return false).
--
-- ROLLBACK (exact): re-create each policy below without its 231 conjunct (has_coached() on the
-- read arms; is_active_coach_of() on the goals / weekly_feedback write arms) -- that is its 000-219
-- body -- restore create_weekly_review / send_communication /
-- update_communication from 189, DROP TRIGGER trg_goals_parties_fixed ON public.goals;
-- DROP FUNCTION public.goals_parties_fixed(); DROP TRIGGER trg_weekly_feedback_author_needs_active
-- ON public.weekly_feedback; DROP FUNCTION public.weekly_feedback_author_needs_active();
-- DROP FUNCTION public.has_coached(uuid).
--
-- DEPENDS ON 185 TOO (Phase 6 WP3-C1, added in place; 231 is applied nowhere): 231's closure of the
-- coach WRITE arms on client_habits, client_nutrition_plans, action_items, coaching_calls (two
-- arms), workout_program_assignments and coach_video_responses (insert) is 185's ALTER POLICY; 231
-- adds only extra permissive SELECT policies, which restrict nothing. On a database without 185 (QA's
-- shape: 182-186 not applied) the old coach-only arms would still let an ended or unrelated coach
-- read and write those rows, and 231's claim "only the ACTIVE coach writes" would be false. So 231
-- refuses to apply until those seven arms carry is_active_coach_of. The 182-186 window (OD-15 / Z3)
-- must therefore precede 231 on QA.

BEGIN;

DO $dep_c3$
BEGIN
  -- Phase 6 WP3-C3 dependency guard: 231's has_coached() trusts that the parties never write 'suspended' and that the client's
  -- end is server-stamped (203).
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.coach_client_relationships') AND tgname = 'trg_relationship_transitions' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'migration 231 requires migrations 203 to be applied first';
  END IF;
END
$dep_c3$;

DO $dep185$
DECLARE v_missing text;
BEGIN
  SELECT string_agg(a.tbl || ' / ' || a.pol, '; ') INTO v_missing
    FROM (VALUES ('client_habits', 'coach client habits'),
                 ('action_items', 'coach manages assigned action items'),
                 ('coaching_calls', 'Coach and client can see calls'),
                 ('coaching_calls', 'calls_participant_access'),
                 ('coach_video_responses', 'Coach can insert video responses'),
                 ('client_nutrition_plans', 'coach client nutrition'),
                 ('workout_program_assignments', 'coaches manage assignments')) AS a(tbl, pol)
   WHERE NOT EXISTS (SELECT 1 FROM pg_policies p
                      WHERE p.schemaname = 'public' AND p.tablename = a.tbl AND p.policyname = a.pol
                        AND coalesce(p.qual, '') || ' ' || coalesce(p.with_check, '') ~ 'is_active_coach_of');
  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION '231 needs 185 first: these coach arms do not require an active relationship: %', v_missing;
  END IF;
END
$dep185$;

-- ── the hinge ────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.has_coached(p_client uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
  SELECT p_client IS NOT NULL
     AND (p_client = (SELECT auth.uid())
          OR EXISTS (SELECT 1 FROM public.coach_client_relationships r
                      WHERE r.coach_id  = (SELECT auth.uid())
                        AND r.client_id = p_client
                        AND r.status IN ('active', 'suspended', 'cancelled')));
$function$;
COMMENT ON FUNCTION public.has_coached(uuid) IS
  '231: the caller is the client, or holds a relationship with it that reached the coaching stage '
  '(active, suspended, cancelled). Gates every coach_id-keyed READ arm. OD-42 hinge: the drafts in '
  'supabase/proposed/od42/ redefine only this body.';
REVOKE ALL ON FUNCTION public.has_coached(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_coached(uuid) TO authenticated, service_role;

-- ── D1: keyed read arms ─────────────────────────────────────────────────────────────────────
DROP POLICY IF EXISTS "client reads own action items" ON public.action_items;
CREATE POLICY "client reads own action items" ON public.action_items
  FOR SELECT TO authenticated
  USING (client_id = (SELECT auth.uid())
         OR (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id)));

DROP POLICY IF EXISTS "authoring coach reads own client habits" ON public.client_habits;
CREATE POLICY "authoring coach reads own client habits" ON public.client_habits
  FOR SELECT TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id));

DROP POLICY IF EXISTS "authoring coach reads own client nutrition plans" ON public.client_nutrition_plans;
CREATE POLICY "authoring coach reads own client nutrition plans" ON public.client_nutrition_plans
  FOR SELECT TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id));

DROP POLICY IF EXISTS "coach reads client schedules" ON public.client_schedules;
CREATE POLICY "coach reads client schedules" ON public.client_schedules
  FOR SELECT TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id));

DROP POLICY IF EXISTS "Coach and client can see video responses" ON public.coach_video_responses;
CREATE POLICY "Coach and client can see video responses" ON public.coach_video_responses
  FOR SELECT TO authenticated
  USING (client_id = (SELECT auth.uid())
         OR (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id)));

DROP POLICY IF EXISTS "authoring coach reads own coaching calls" ON public.coaching_calls;
CREATE POLICY "authoring coach reads own coaching calls" ON public.coaching_calls
  FOR SELECT TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id));

DROP POLICY IF EXISTS "comm read" ON public.communications;
CREATE POLICY "comm read" ON public.communications
  FOR SELECT TO authenticated
  USING ((subject_id = (SELECT auth.uid()) AND status = 'sent')
         OR (coach_id = (SELECT auth.uid()) AND public.has_coached(subject_id))
         OR EXISTS (SELECT 1 FROM public.user_profiles
                     WHERE id = (SELECT auth.uid()) AND role IN ('admin', 'content_manager')));

DROP POLICY IF EXISTS "coach reads client goals" ON public.goals;
CREATE POLICY "coach reads client goals" ON public.goals
  FOR SELECT TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id));

DROP POLICY IF EXISTS "coaches read feedback" ON public.workout_feedback;
CREATE POLICY "coaches read feedback" ON public.workout_feedback
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid())
         OR (coach_id = (SELECT auth.uid()) AND public.has_coached(user_id))
         OR public.is_active_coach_of(user_id));

DROP POLICY IF EXISTS "authoring coach reads own program assignments" ON public.workout_program_assignments;
CREATE POLICY "authoring coach reads own program assignments" ON public.workout_program_assignments
  FOR SELECT TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.has_coached(client_id));

DROP POLICY IF EXISTS "pred read" ON public.predictions;
CREATE POLICY "pred read" ON public.predictions
  FOR SELECT TO authenticated
  USING (subject_id = (SELECT auth.uid())
         OR (EXISTS (SELECT 1 FROM public.workout_programs p
                      WHERE p.id = predictions.program_id AND p.coach_id = (SELECT auth.uid()))
             AND public.has_coached(subject_id))
         OR EXISTS (SELECT 1 FROM public.user_profiles
                     WHERE id = (SELECT auth.uid()) AND role IN ('admin', 'content_manager')));

-- weekly_feedback: the program author reads rows about clients it coaches (or coached), and rows
-- not yet tied to a subject; it WRITES only about its ACTIVE clients (D2). The subject is resolved
-- by trg_weekly_feedback_integrity (BEFORE) before RLS checks the new row.
DROP POLICY IF EXISTS "weekly fb read" ON public.weekly_feedback;
CREATE POLICY "weekly fb read" ON public.weekly_feedback
  FOR SELECT TO authenticated
  USING (subject_id = (SELECT auth.uid())
         OR (EXISTS (SELECT 1 FROM public.workout_programs p
                      WHERE p.id = weekly_feedback.program_id AND p.coach_id = (SELECT auth.uid()))
             AND (subject_id IS NULL OR public.has_coached(subject_id)))
         OR public.is_active_coach_of(subject_id));

DROP POLICY IF EXISTS "weekly fb insert" ON public.weekly_feedback;
CREATE POLICY "weekly fb insert" ON public.weekly_feedback
  FOR INSERT TO authenticated
  WITH CHECK (subject_id = (SELECT auth.uid())
              OR (EXISTS (SELECT 1 FROM public.workout_programs p
                           WHERE p.id = weekly_feedback.program_id AND p.coach_id = (SELECT auth.uid()))
                  AND (subject_id IS NULL OR public.is_active_coach_of(subject_id))));

DROP POLICY IF EXISTS "weekly fb update" ON public.weekly_feedback;
CREATE POLICY "weekly fb update" ON public.weekly_feedback
  FOR UPDATE TO authenticated
  USING (subject_id = (SELECT auth.uid())
         OR (EXISTS (SELECT 1 FROM public.workout_programs p
                      WHERE p.id = weekly_feedback.program_id AND p.coach_id = (SELECT auth.uid()))
             AND (subject_id IS NULL OR public.is_active_coach_of(subject_id))))
  WITH CHECK (subject_id = (SELECT auth.uid())
              OR (EXISTS (SELECT 1 FROM public.workout_programs p
                           WHERE p.id = weekly_feedback.program_id AND p.coach_id = (SELECT auth.uid()))
                  AND (subject_id IS NULL OR public.is_active_coach_of(subject_id))));

-- ── D2: goals ───────────────────────────────────────────────────────────────────────────────
DROP POLICY IF EXISTS "coach updates client goals" ON public.goals;
CREATE POLICY "coach updates client goals" ON public.goals
  FOR UPDATE TO authenticated
  USING (coach_id = (SELECT auth.uid()) AND public.is_active_coach_of(client_id))
  WITH CHECK (coach_id = (SELECT auth.uid()) AND public.is_active_coach_of(client_id));

-- A goal belongs to its client for good; only that client re-keys it to a coach.
-- (The client_id pin is what stops a coach moving a goal between two of its ACTIVE clients -- the
-- policy alone allows that; harness G04. The coach_id clause is defence in depth: no policy today
-- lets anyone but the client change coach_id, so its mutant survives by construction.)
CREATE OR REPLACE FUNCTION public.goals_parties_fixed()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                                   -- service path
  END IF;
  IF NEW.client_id IS DISTINCT FROM OLD.client_id THEN
    RAISE EXCEPTION 'goals: a goal stays in its client''s account' USING ERRCODE = '42501';
  END IF;
  IF NEW.coach_id IS DISTINCT FROM OLD.coach_id AND v_uid IS DISTINCT FROM OLD.client_id THEN
    RAISE EXCEPTION 'goals: only the client chooses which coach a goal is shared with'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.goals_parties_fixed() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_goals_parties_fixed ON public.goals;
CREATE TRIGGER trg_goals_parties_fixed
  BEFORE UPDATE ON public.goals
  FOR EACH ROW EXECUTE FUNCTION public.goals_parties_fixed();

-- ── D4 + D2: the communication engine ───────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.create_weekly_review(p_subject uuid, p_program uuid, p_week integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_brief jsonb;
  v_id uuid;
  v_author uuid;
  v_uid uuid := (SELECT auth.uid());
  v_coach uuid;
BEGIN
  IF NOT public.can_act_for(p_subject) THEN
    RAISE EXCEPTION 'not authorized for this subject' USING ERRCODE = '42501';
  END IF;
  v_brief := public.assemble_weekly_review(p_subject, p_program, p_week);
  IF v_brief->>'status' <> 'ok' THEN RETURN v_brief; END IF;

  -- 231: the draft goes only to someone entitled to the subject (the subject, or an ACTIVE coach).
  SELECT coach_id INTO v_author FROM public.workout_programs WHERE id = p_program;
  v_coach := CASE
    WHEN v_author IS NOT NULL AND (v_author = p_subject OR EXISTS (
           SELECT 1 FROM public.coach_client_relationships r
            WHERE r.coach_id = v_author AND r.client_id = p_subject AND r.status = 'active'))
      THEN v_author
    WHEN v_uid IS NOT NULL AND (v_uid = p_subject OR public.is_active_coach_of(p_subject))
      THEN v_uid
  END;
  IF v_coach IS NULL THEN
    RAISE EXCEPTION 'no coach entitled to this subject can receive the review' USING ERRCODE = '42501';
  END IF;

  INSERT INTO communications(subject_id, coach_id, program_id, type, brief, source_refs, status)
  VALUES (p_subject, v_coach, p_program, 'weekly_review',
          v_brief, v_brief->'source_refs', 'draft')
  RETURNING id INTO v_id;
  RETURN v_brief || jsonb_build_object('communication_id', v_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.send_communication(p_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_n integer;
BEGIN
  UPDATE communications
     SET status = 'sent', approved_by = auth.uid(), approved_at = now(), sent_at = now()
   WHERE id = p_id
     AND ((coach_id = auth.uid()
           AND (subject_id = auth.uid() OR public.is_active_coach_of(subject_id)))   -- 231
          OR EXISTS (SELECT 1 FROM user_profiles
                      WHERE id = auth.uid() AND role IN ('admin', 'content_manager')));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    RAISE EXCEPTION 'not found or not authorized' USING ERRCODE = '42501';
  END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_communication(p_id uuid, p_client_text text, p_coach_text text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_n integer;
BEGIN
  UPDATE communications
     SET client_text = p_client_text, coach_text = p_coach_text
   WHERE id = p_id
     AND ((coach_id = auth.uid()
           AND (subject_id = auth.uid() OR public.is_active_coach_of(subject_id)))   -- 231
          OR EXISTS (SELECT 1 FROM user_profiles
                      WHERE id = auth.uid() AND role IN ('admin', 'content_manager')));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    RAISE EXCEPTION 'not found or not authorized' USING ERRCODE = '42501';
  END IF;
END;
$function$;

-- grants restated (116 pattern: authenticated + service_role only)
REVOKE ALL ON FUNCTION public.create_weekly_review(uuid, uuid, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.send_communication(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_communication(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_weekly_review(uuid, uuid, integer) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.send_communication(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.update_communication(uuid, text, text) TO authenticated, service_role;

COMMIT;
