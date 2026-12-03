-- Migration 212. Only a coach offers bookable availability. (Core follow-up S-03, P3.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["212"]. Replaces two duplicate write policies with one; no trigger,
-- no grant, no data change.
--
-- THE DEFECT (supabase/tests/local/followups_211_213_replay.sql, rows A01-A03)
--   coach_availability carries two identical write policies, "Coaches manage own availability"
--   (002) and "coach_manage_availability" (011): FOR ALL TO authenticated USING (coach_id =
--   auth.uid()), no WITH CHECK, so the USING expression doubles as the check. Neither has a role
--   check: ANY signed-in member -- client, vendor, a member with no coach -- inserts slots naming
--   itself as the coach. Those slots are readable by every member ("members read availability")
--   and are the first half of the self-booking 206 closed. 206 refuses the booking; the slots
--   themselves are still created and listed.
--
-- THE INTENDED WRITERS (read from the code, not invented)
--   * coach_availability_screen.dart is the only writer: insert (_save), delete (_delete),
--     and the cancel path's is_booked reopen. It is reached from the coach shell only
--     (app_shell.dart coach bottom bar -> /coach-directory -> "Availability", and the coach
--     dashboard), which shows for role = 'coach'.
--   * The booking client never writes a slot (187: the database keeps is_booked, through a
--     SECURITY DEFINER trigger that RLS does not govern).
--
-- THE RULE
--   One policy, "coaches manage own availability", FOR ALL TO authenticated:
--     USING      (coach_id = auth.uid())                                -- unchanged
--     WITH CHECK (coach_id = auth.uid() AND is_coach_profile(auth.uid()))
--   so INSERT, and the new row of an UPDATE, need role = 'coach' (113's predicate, already used
--   by the coach_client_relationships INSERT policy). SELECT and DELETE of one's own rows are
--   unchanged: an account that is no longer a coach can still see and remove the slots it made.
--   The member-wide read ("members read availability") and 187's triggers are unchanged.
--
-- BEFORE APPLYING (authorized environment, read-only; does not block -- existing rows stay):
--   SELECT count(*) FROM coach_availability a
--    WHERE NOT EXISTS (SELECT 1 FROM user_profiles p WHERE p.id = a.coach_id AND p.role = 'coach');
--
-- Reversible: restore 002's and 011's two policies
--   CREATE POLICY "Coaches manage own availability" ON public.coach_availability
--     FOR ALL TO authenticated USING (coach_id = auth.uid());
--   CREATE POLICY "coach_manage_availability" ON public.coach_availability
--     FOR ALL TO authenticated USING (auth.uid() = coach_id);
--   and DROP POLICY "coaches manage own availability" ON public.coach_availability;

BEGIN;

DROP POLICY IF EXISTS "Coaches manage own availability" ON public.coach_availability;
DROP POLICY IF EXISTS "coach_manage_availability"       ON public.coach_availability;
DROP POLICY IF EXISTS "coaches manage own availability" ON public.coach_availability;

CREATE POLICY "coaches manage own availability"
  ON public.coach_availability FOR ALL TO authenticated
  USING      (coach_id = (SELECT auth.uid()))
  WITH CHECK (coach_id = (SELECT auth.uid())
              AND public.is_coach_profile((SELECT auth.uid())));

COMMENT ON POLICY "coaches manage own availability" ON public.coach_availability IS
  '212: a coach writes its own slots; only role = coach may create or change one '
  '(SELECT/DELETE of one''s own rows are unchanged).';

COMMIT;
