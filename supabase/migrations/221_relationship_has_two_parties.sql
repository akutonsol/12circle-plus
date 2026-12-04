-- Migration 221. A coaching relationship has two different parties -- as a CHECK, not only as the
-- guards of each writer. (Phase 5 hardening, 2026-12-03: review R1-8, P3.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["221"]. Adds one CHECK constraint, NOT VALID; validates nothing, changes
-- no row, policy, trigger or grant.
-- Depends on: 001 (coach_client_relationships). Complements 113 (INSERT policy coach_id <> client_id
-- for signed-in writers), 204 (activate_paid_relationship refuses client = coach) and 194/218
-- (accept_coach_invite refuses the inviter's own account) -- each of which is a writer's own guard.
--
-- THE DEFECT (supabase/tests/local/hardening_220_223_replay.sql, rows X01-X02; mutant M23 of review R1)
--   Nothing in the TABLE says coach_id <> client_id. Every SECURITY DEFINER writer (accept_coach_invite,
--   activate_paid_relationship) and the service path bypass 113's policy, so a self-relationship is
--   one missing line away: review R1's mutant M23 removed 218's `v_inv.coach_id = v_uid` guard and a
--   coach accepting its own invite became its own "active coach" -- unnoticed by every harness.
--   A self-relationship makes is_active_coach_of(self) true, which several policies read as
--   "a coach's view of its client".
--
-- THE RULE: CHECK (coach_id <> client_id) NOT VALID. Postgres then refuses (23514) every NEW row and
--   every UPDATED row where the two are equal, from any writer including the service role and
--   definer functions; rows that already exist are not checked until VALIDATE.
--   Consequence for a legacy self-row (if any exists): any UPDATE of it fails until it is repaired
--   -- which is why the count below comes first.
--
-- BEFORE VALIDATE (authorized environment, READ-ONLY; the owner/ops runs it, nothing here does):
--   SELECT count(*) AS self_relationships
--     FROM public.coach_client_relationships
--    WHERE coach_id = client_id;
--   0  -> ALTER TABLE public.coach_client_relationships
--           VALIDATE CONSTRAINT coach_client_relationships_two_parties;   (a separate, later step)
--   >0 -> what to do with those rows (end them, delete them) is an owner decision; do not VALIDATE.
--
-- Reversible: ALTER TABLE public.coach_client_relationships
--               DROP CONSTRAINT coach_client_relationships_two_parties;

BEGIN;

ALTER TABLE public.coach_client_relationships
  DROP CONSTRAINT IF EXISTS coach_client_relationships_two_parties;
ALTER TABLE public.coach_client_relationships
  ADD CONSTRAINT coach_client_relationships_two_parties CHECK (coach_id <> client_id) NOT VALID;

COMMENT ON CONSTRAINT coach_client_relationships_two_parties ON public.coach_client_relationships IS
  'Migration 221 (R1-8): a relationship''s coach and client are different accounts. NOT VALID until '
  'the owner''s read-only count of existing self-rows is 0 and VALIDATE is run separately.';

COMMIT;
