-- Migration 219. The invitee reads an invite by its CONFIRMED auth email (PROV-INVITEE-READ, review S4).
-- Part of "194-final" under every B5-R option (RELEASE_PLAN_v3), folded into the candidate.
-- Copied verbatim (body below) from the option branch's 206, promoted from
-- supabase/proposed/b5r-option-c/02_PROV_INVITEE_READ_VERIFIED_EMAIL.sql; the draft's header follows.
-- AUTHORED, NOT APPLIED. Declared under environments.qa.pending["219"]. Rollback: re-create 001:348's
-- "invitees read own" policy and drop public.my_confirmed_email().
--
-- PROVISIONAL "PROV-INVITEE-READ" -- NOT a migration, NOT numbered, NOT applied. Review S4
-- (security run 2026-12-02), drafted in the closure run. Fold into the 194 batch.
-- 001:348 "invitees read own" matches coach_invites.invitee_email to user_profiles.email -- a
-- copy taken at sign-up that never follows a change of sign-in email, compared case-sensitively.
-- A member keeps reading invites (and their tokens) sent to an address they no longer use, and
-- cannot see one sent to their current address in different case. No app code reads invites as
-- the invitee (the coach's list reads coach_id = self), so this changes no shipped screen.
-- Rule: the invitee is whoever holds the CONFIRMED auth email the invite was sent to.
-- Alternative for the owner: drop the policy outright (no reader; under B5-R option A/C the
-- invitee's view is preview_coach_invite).
BEGIN;
CREATE OR REPLACE FUNCTION public.my_confirmed_email()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT lower(email) FROM auth.users WHERE id = (SELECT auth.uid()) AND email_confirmed_at IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.my_confirmed_email() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_confirmed_email() TO authenticated;
DROP POLICY IF EXISTS "invitees read own" ON public.coach_invites;
CREATE POLICY "invitees read own" ON public.coach_invites
  FOR SELECT TO authenticated
  USING (lower(invitee_email) = public.my_confirmed_email());
COMMIT;
