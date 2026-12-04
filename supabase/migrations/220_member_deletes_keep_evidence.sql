-- Migration 220. A member cannot DELETE the record of something that happened: its coaching
-- calls, its completed workout sessions, and its paid or attended event registrations.
-- (Phase 5 hardening, 2026-12-03: review R1-1 (P2) and review R3-1 (P2).)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["220"]. Adds three RESTRICTIVE FOR DELETE policies; changes no
-- existing policy, trigger, grant or row.
-- Depends on: 001 (the tables and their member FOR ALL policies), 187 (coaching_calls_sync_slot,
-- which reopens a slot when its call row is deleted), 206/211 (the client's call lifecycle),
-- 207/215 (the session lifecycle), 205/214 (registration attendance and payment). Independent of
-- their order: it names only columns that exist since 001/138.
--
-- THE DEFECT (supabase/tests/local/hardening_220_223_replay.sql, rows D01-D07)
--   Every lifecycle rule on these tables is a BEFORE INSERT/UPDATE trigger, and each table has a
--   member write policy FOR ALL USING (own row): coaching_calls "Coach and client can see calls" /
--   "calls_participant_access" (client_id = auth.uid() OR the active coach), workout_sessions
--   "users manage own sessions", event_registrations "users manage own registrations". So the
--   member DELETEs what the triggers protect:
--     * a client deletes a call its coach marked completed -- 211 forbids the client to cancel it,
--       the DELETE erases it, and 187's sync trigger then REOPENS the slot (R3-D3's impact again);
--     * a member deletes its completed workout session (its set logs cascade with it; any points
--       already awarded for it stay);
--     * a member deletes a registration it PAID for, or that its host CHECKED IN (the payment row
--       stays 'paid'; the attendance evidence 205 protects is gone).
--
-- THE INTENDED WRITERS (read from the code, not invented; grep `.delete()` in apps/mobile/lib)
--   * No app path deletes a coaching_calls, workout_sessions or event_registrations row as a
--     member. Calls are cancelled (status), sessions abandoned (status), tickets never removed.
--   * The I-WRK-01 live fixture (and wrk01_fixture_202_replay.sql) deletes its own ABANDONED
--     session as the fixture identity -- unchanged (only completed sessions are kept).
--   * A vendor deleting its event removes the event's registrations by ON DELETE CASCADE, and a
--     deleted slot / account cascades likewise: referential actions are not subject to RLS, so
--     none of them is affected.
--
-- THE RULE (RLS, signed-in callers; the service role and the table owner bypass RLS as before)
--   coaching_calls       a DELETE by the call's CLIENT (who is not also its coach) matches no row.
--                        The client never deletes a call; the coach's DELETE is unchanged (the coach
--                        already records what happened; deleting is not a new power).
--   workout_sessions     a DELETE of a session whose status is 'completed' matches no row.
--   event_registrations  a DELETE of a registration that is paid, checked in, or 'attended'
--                        matches no row.
--   A refused DELETE answers like any RLS-filtered statement: 0 rows, no error (the app never
--   issues one; a caller that asks for the row back sees that nothing was deleted).
--
-- WHAT THIS DOES NOT DECIDE (owner, proposed NEW-DELETE): whether a member may erase its OWN
-- history at all -- privacy / account-deletion (R3-2, NEW-ERASURE) may require exactly that, through
-- an audited server path. This migration refuses only the member's direct DELETE of evidential
-- rows; a future erasure RPC (SECURITY DEFINER, or the service role) is not affected by it.
--
-- BEFORE APPLYING (authorized environment, read-only; nothing blocks): none needed -- no row is
-- read or changed.
--
-- Reversible:
--   DROP POLICY "client never deletes its calls" ON public.coaching_calls;
--   DROP POLICY "completed sessions are kept" ON public.workout_sessions;
--   DROP POLICY "paid or attended registrations are kept" ON public.event_registrations;

BEGIN;

DROP POLICY IF EXISTS "client never deletes its calls" ON public.coaching_calls;
CREATE POLICY "client never deletes its calls" ON public.coaching_calls
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (client_id IS DISTINCT FROM (SELECT auth.uid()) OR coach_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "completed sessions are kept" ON public.workout_sessions;
CREATE POLICY "completed sessions are kept" ON public.workout_sessions
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (status IS DISTINCT FROM 'completed');

DROP POLICY IF EXISTS "paid or attended registrations are kept" ON public.event_registrations;
CREATE POLICY "paid or attended registrations are kept" ON public.event_registrations
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (paid IS NOT TRUE AND checked_in_at IS NULL AND status IS DISTINCT FROM 'attended');

COMMENT ON POLICY "client never deletes its calls" ON public.coaching_calls IS
  'Migration 220 (R1-1/R3-1): a call''s client cannot delete it (the app never does; 187 would reopen the slot).';
COMMENT ON POLICY "completed sessions are kept" ON public.workout_sessions IS
  'Migration 220 (R3-1): a completed workout session is not deleted by a member.';
COMMENT ON POLICY "paid or attended registrations are kept" ON public.event_registrations IS
  'Migration 220 (R3-1): a paid, checked-in or attended registration is not deleted by a member.';

COMMIT;
