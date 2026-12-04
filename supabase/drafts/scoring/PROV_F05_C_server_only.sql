-- PROVISIONAL "PROV-F05-C" -- NOT a migration, NOT numbered, NOT applied. OWNER DECISION F05 IS NOT MADE:
-- one of three variants (see PROV_F05_A_coach_or_admin.sql for the defect). Tests: p5_f05_replay.sql -v variant=C.
--
-- VARIANT C: no client writes a challenge (INSERT/UPDATE); they are created by the service path (seed,
-- admin tooling, a future RPC). A creator may still DELETE its own earlier rows. This matches the app as
-- shipped: nothing calls createChallenge, so no app flow changes.
-- Consequence: the most restrictive; a future "coach creates a challenge" feature needs a server RPC (or
-- variant A) first.
-- Reversible: DROP POLICY "creators delete own challenges"; recreate 001's "coaches manage challenges".
BEGIN;
DROP POLICY "coaches manage challenges" ON public.challenges;
CREATE POLICY "creators delete own challenges" ON public.challenges
  FOR DELETE TO authenticated USING (coach_id = (SELECT auth.uid()));
COMMIT;
