-- Migration 218. An invite's sender must be a coach; invite columns are server-owned
-- (PROV-194-INVITER). Part of "194-final" under EVERY B5-R option (RELEASE_PLAN_v3 section 2), so it
-- is folded into the candidate independently of the option choice.
-- Closes independent review 1 F1 (P1, candidate): a CLIENT account planted a coach_invites row naming
-- itself as coach; 194's SECURITY DEFINER accept_coach_invite skipped 113's is_coach_profile check and
-- made the client the "active coach" of the victim. Also requires a CONFIRMED email to accept (review 1 F3).
-- NOT CLOSED HERE: G-1 (an invite link restores a relationship the client ended, silently, on open)
-- -- that needs the chosen B5-R option's confirmation step (A or C) and its app half (OD-05, OD-25).
-- Copied verbatim (body below) from the option branch's 205 (option/b5r-c-integrated-core), itself
-- promoted verbatim from supabase/proposed/b5r-option-c/01_PROV_194_INVITER_IS_COACH.sql; the draft's
-- own header follows for traceability. The option branch must DROP its copy when rebased.
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["218"].
-- Requires 194 (it redefines accept_coach_invite). Rollback: re-run 194's accept_coach_invite STATEMENT
-- ALONE (the 194 file refuses while 218's body is live -- review R1-3) and
-- 001's "coaches manage invites" policy, and restore the table grants (see the body).
--
-- PROVISIONAL "PROV-194-INVITER" — NOT a migration, NOT numbered, NOT applied anywhere.
-- Fold into migration 194 BEFORE 194 is applied (194 is pending on QA, so editing it is
-- possible; once applied, ship this as its own migration instead).
--
-- DEFECT (B5, reproduced on the 000-202 loopback replay, rolled back):
--   a user whose role is CLIENT inserts coach_invites(coach_id = self, invitee_email =
--   victim) — allowed by "coaches manage invites" (001:347, USING only, no role check) —
--   and send-invite-email (checks only that the caller is signed in) mails the victim a
--   platform invite. When the victim accepts, accept_coach_invite (194, SECURITY DEFINER)
--   inserts an ACTIVE relationship with the client as coach, bypassing 113's
--   is_coach_profile(coach_id) INSERT check. is_active_coach_of(victim) is then true for
--   the attacker, who reads the victim's health records (weekly_checkins notes verified).
-- FIX: (1) accept refuses an inviter who is not a coach, with 194's one refusal, and
--          (review S3) a caller whose email is not confirmed;
--      (2) only a coach may create an invite row (WITH CHECK; it also applies to UPDATE,
--          so a coach later demoted cannot edit their old invites -- minor).
--      (3) column privileges: the server owns token, created_at, expires_at, status and
--          accepted_at (security-run review F1/F2/S6).
-- EMAIL HALF: send-invite-email now mails only the caller's own pending, unexpired invite,
-- as coach/admin (fb51fa6, b24c3cf; not deployed). Anyone can still REGISTER as a coach,
-- so neither half stops a self-registered coach (B5-R): see PROV_B5R_OPTION_A.
-- Owner approval required (security migration). Not a product-rule change: 113 already
-- says a relationship's coach must be a coach profile.
--
-- APPLY ORDER (Phase 5 hardening, review R1-3): REFUSES unless 194's accept_coach_invite(text) exists
-- (this file redefines it); and 194 refuses once this body is live (re-applying 194 after this file
-- would silently drop the coach-inviter and confirmed-email checks).
-- Rollback note (review R1, cosmetic): also restore 001's table grants on coach_invites
-- (GRANT INSERT, UPDATE ON public.coach_invites TO authenticated) when rolling back (3).

BEGIN;

DO $order$
BEGIN
  IF to_regprocedure('public.accept_coach_invite(text)') IS NULL THEN
    RAISE EXCEPTION 'migration 218 requires migration 194 (public.accept_coach_invite(text)) to be applied first';
  END IF;
END
$order$;

-- (1)
CREATE OR REPLACE FUNCTION public.accept_coach_invite(p_token text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_email text;
  v_inv   public.coach_invites%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'not authenticated' USING ERRCODE = '42501';
  END IF;

  -- Security run 2026-12-02 (review S3): "verified" means confirmed.
  SELECT lower(email) INTO v_email FROM auth.users
   WHERE id = v_uid AND email_confirmed_at IS NOT NULL;

  SELECT * INTO v_inv FROM public.coach_invites
   WHERE token = p_token
   FOR UPDATE;

  IF NOT FOUND
     OR v_inv.status IS DISTINCT FROM 'pending'
     OR (v_inv.expires_at IS NOT NULL AND v_inv.expires_at <= now())
     OR v_inv.coach_id IS NULL
     OR v_inv.coach_id = v_uid
     -- PROV-194-INVITER: the inviter must be a coach. Any signed-in user can insert a
     -- coach_invites row naming themselves (001:347), and this definer INSERT bypasses
     -- 113's is_coach_profile(coach_id) check on coach_client_relationships.
     OR NOT public.is_coach_profile(v_inv.coach_id)
     OR v_email IS NULL
     OR lower(v_inv.invitee_email) IS DISTINCT FROM v_email THEN
    RAISE EXCEPTION 'invite not valid' USING ERRCODE = '42501';
  END IF;

  -- Read by trg_relationship_activated_by (193): this activation is an invite.
  PERFORM set_config('app.relationship_activation', 'invite', true);

  INSERT INTO public.coach_client_relationships
         (client_id, coach_id, status, initiated_by, activated_at)
  VALUES (v_uid, v_inv.coach_id, 'active', 'coach', now())
  ON CONFLICT (client_id, coach_id) DO UPDATE
     SET status = 'active', activated_at = now()
   WHERE public.coach_client_relationships.status IS DISTINCT FROM 'active';

  PERFORM set_config('app.relationship_activation', '', true);

  UPDATE public.coach_invites
     SET status = 'accepted', accepted_at = now()
   WHERE id = v_inv.id;

  -- Both parties are told, durably (the app signs in and moves on; there is no
  -- screen to say it on).
  INSERT INTO public.notifications (recipient_id, type, title, body, data, read)
  VALUES
    (v_uid, 'invite_accepted', 'You''re connected with your coach',
     'You joined from your coach''s invite. Your coach can now see your progress.',
     jsonb_build_object('coach_id', v_inv.coach_id), false),
    (v_inv.coach_id, 'invite_accepted', 'Your invite was accepted',
     coalesce(nullif(trim((SELECT coalesce(first_name,'') || ' ' || coalesce(last_name,'')
                            FROM public.user_profiles WHERE id = v_uid)), ''), 'A client')
       || ' joined from your invite.',
     jsonb_build_object('client_id', v_uid), false);

  RETURN v_inv.coach_id;
END;
$function$;

-- (3) Security run 2026-12-02 (independent review F1/F2/S6): the coach could write EVERY
-- column of its own invite rows -- created_at (defeats any "signed up after the invite"
-- rule), status/accepted_at (re-arm a used invite: one tap re-activates an ended
-- relationship), expires_at (NULL = never expires) and token (choose your own). The app
-- inserts only coach_id + invitee_email (coach_relationship_service.dart sendInvite) and
-- never updates an invite; the server owns every other column. A coach may still read
-- and delete its own invites (the policy below), which is how one is withdrawn.
REVOKE INSERT, UPDATE, TRUNCATE, REFERENCES, TRIGGER ON public.coach_invites FROM authenticated, anon;
GRANT INSERT (coach_id, invitee_email) ON public.coach_invites TO authenticated;

-- (2) Invites are created only by coaches. SELECT/UPDATE/DELETE stay "own" (001:347).
DROP POLICY IF EXISTS "coaches manage invites" ON public.coach_invites;
CREATE POLICY "coaches manage invites" ON public.coach_invites
  FOR ALL TO authenticated
  USING (coach_id = (SELECT auth.uid()))
  WITH CHECK (coach_id = (SELECT auth.uid()) AND public.is_coach_profile((SELECT auth.uid())));

COMMIT;
