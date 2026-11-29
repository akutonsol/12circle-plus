-- Migration 202. A set log can be written only into the caller's own workout
-- session. (C14-MIG-02, R1-D; owner approval Z2, 2026-11-29: "I approve R1-D
-- set-log ownership for engineering work only. Inspect the implementation and
-- existing draft, implement the smallest safe fix, run local replay and
-- cross-account negative tests, create a PR, and obtain green CI. Do not apply
-- it to QA or production.")
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["202"]. Numbered 202 after 201 (#242, R1-A), on whose
-- head it is stacked so the sequence stays contiguous; it does not depend on
-- 196-201 (none of them touches workout_set_logs or workout_sessions).
--
-- THE DEFECT (supabase/tests/local/set_logs_own_session_202_replay.sql)
--   001:370 gives workout_set_logs one write policy,
--     "users manage own set logs" FOR ALL USING (user_id = auth.uid())
--   with no WITH CHECK, so USING is reused: the only write condition is that the
--   row names the caller. Nothing ties the row's session to its owner. Any
--   signed-in user who knows another member's session id (an active coach reads
--   it through 100's session policy; a delayed write after an account switch
--   carries it) can INSERT a set log stamped with their own user_id into that
--   session. That row occupies the member's (session_id, set_id) slot
--   (uq_workout_set_logs_set_identity, 106): the member's own save of that set
--   then hits 23505, cannot update the foreign row it cannot see, and fails
--   ("the row for this set was not updated", workout_service.dart). Foreign rows
--   also ride along on the member's session (cascade-deleted with it).
--
-- THE RULE
--   * INSERT and UPDATE: the row names the caller (unchanged) AND its session
--     exists and belongs to the caller. A NULL session_id is refused for a
--     signed-in caller (the app always writes the bound session:
--     workout_service.dart _writeSetLog).
--   * SELECT and DELETE: unchanged — the USING clause is the same
--     (user_id = auth.uid()); the coach read policy (100) is untouched.
--   * Moving a row between sessions was already refused by 120's
--     workout_set_logs_protect_history trigger; this adds nothing there.
--   * Existing rows are not touched or re-checked (a policy WITH CHECK applies to
--     rows being written). Before applying, count rows that could no longer be
--     UPDATEd (NULL or foreign session):
--       SELECT count(*) FROM workout_set_logs l
--         LEFT JOIN workout_sessions s ON s.id = l.session_id
--        WHERE l.session_id IS NULL OR l.user_id IS DISTINCT FROM s.user_id;
--   * The service path (service_role, which bypasses RLS) is unchanged.
--   Habit-log ownership (R1-E) is NOT part of this migration.
--
-- Reversible:
--   ALTER POLICY "users manage own set logs" ON public.workout_set_logs
--     USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

BEGIN;

ALTER POLICY "users manage own set logs" ON public.workout_set_logs
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.workout_sessions s
       WHERE s.id = workout_set_logs.session_id
         AND s.user_id = (SELECT auth.uid())
    )
  );

COMMIT;
