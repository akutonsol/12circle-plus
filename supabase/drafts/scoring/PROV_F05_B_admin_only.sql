-- PROVISIONAL "PROV-F05-B" -- NOT a migration, NOT numbered, NOT applied. OWNER DECISION F05 IS NOT MADE:
-- one of three variants (see PROV_F05_A_coach_or_admin.sql for the defect). Tests: p5_f05_replay.sql -v variant=B.
--
-- VARIANT B: challenges are a platform programme -- only an admin (is_admin(): user_profiles.role='admin')
-- writes them. Coaches and members can read, join and leave; earlier rows stay readable and deletable by
-- their creator, not updatable.
-- Consequence: no coach-run challenges; every public challenge (and every +25/+100 it can pay) is an
-- admin's. The admin layer (admin_can) has no 'Challenges' area today, so this keys on the legacy admin
-- role; adding an area is a separate admin-layer change.
-- Reversible: restore 001's policy text (USING (coach_id = auth.uid()), no WITH CHECK).
BEGIN;
ALTER POLICY "coaches manage challenges" ON public.challenges
  USING (coach_id = (SELECT auth.uid()))
  WITH CHECK (coach_id = (SELECT auth.uid()) AND public.is_admin());
COMMIT;
