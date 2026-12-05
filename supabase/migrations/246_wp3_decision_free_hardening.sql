-- Migration 246. Phase 6 WP3 independent review: the decision-free fixes.
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["246"].
-- Grants, triggers, one CHECK (NOT VALID) and one function-body change; no data change, no table rewrite,
-- no backfill. Ops step after apply (not in this file): read `select value from platform_settings where
-- key = 'marketplace_commission_rate'` and only then VALIDATE CONSTRAINT platform_settings_commission_rate_246.
-- Each fix is a NEW object (a separate trigger) or a REVOKE, never a redefinition of a PENDING
-- migration's function, so no apply-order pair with a pending migration is created. Two earlier,
-- already-applied migrations would undo part of it if someone re-applied them by hand (re-review
-- RR3-3): 151 (re-grants audit_record_event to authenticated) and 162 (puts back the flag-less
-- admin_update_user_name, after which the 246 rename trigger refuses support's RPC rename too --
-- fail-closed). Applied migrations below the frontier are never re-run; do not re-run them.
--
-- DEPENDS ON (by number) ONLY what its own objects use, so it can reach QA without the 182-186
-- window or 231/232 (re-review RR3-2): platform_settings (039), is_content_editor (083), 142/150/151 audit_record_event +
-- audit_mint_pseudonym, 153 admin_role_capabilities / admin_can, 162 admin_update_user_name,
-- is_coach_profile (113), is_admin (019). Refuses to apply without them (guard below). The B3 rule stands
-- on its own (it narrows 203's coach pending -> cancelled; without 231 it is still the app's rule).
--
-- THE FINDINGS (cplus-run/p6/wp3/REVIEW_{A,B}_33c8a52.md; harness wp3_hardening_246_replay)
--   WP3-A1 (P2, pre-existing 142/150/151) audit_record_event, the only writer of the append-only
--     audit_events, is EXECUTE-able by every signed-in member: anyone forges audit rows in any
--     category, unbounded, and 142's freeze trigger makes them permanent. All callers are SECURITY
--     DEFINER functions (checked on the 000-245 catalog: no invoker function calls it) and no Edge
--     Function or app file calls it. B-23-AUD already rules audit events are emitted only by the
--     operations they record. -> service-only.
--   WP3-B3 (P3, new in 231) a coach manufactures has_coached(): it inserts a coach-initiated pending
--     row for any client (113) and moves it pending -> cancelled (203 allows it), and 231 counts
--     any 'cancelled' row as "coached". Same from a client's request it never accepted. The app's
--     coach paths only approve (active) or decline (rejected): coach_relationship_service.dart.
--     -> a coach may not move its own pending relationship to 'cancelled' (decline = 'rejected').
--   WP3-B2 (P2, pre-existing 005/050) any signed-in member, a client included, publishes its own
--     exercise to the global library (visibility 'global', submission_status 'approved'): 226/228
--     pin the review fields but not these two. Interim, decision-free half: only a coach or a
--     content editor may put an exercise into global or approved; the app opens the create screen
--     only to coaches/admins (train_hub_screen.dart, exercise_database_screen.dart), so no app user
--     loses anything. WHETHER a coach's global exercise should bypass approval is OD-32 (OD-10 superseded) and
--     is NOT decided here (the app still auto-approves a coach's global exercise, as today).
--   WP3-A4 (P3, pre-existing 153) admin_role_capabilities -- the matrix admin_can() reads -- is
--     written by any admin with no audit row (241 audits assignments and platform_settings only).
--   WP3-A9 / RR-1 (P4, pre-existing 232) a coach who also holds `support` renames its own active
--     clients by a direct UPDATE: 232's name-only allowance keys on the capability, not on the
--     audited RPC, so no user_profiles.name.set event, no trim, no 100-character cap.
--     -> admin_update_user_name raises a transaction-local flag around its UPDATE; a separate
--     trigger refuses a name change of SOMEONE ELSE's profile by a non-admin unless the flag is up.
--     A PostgREST client cannot set the flag (same envelope as circle12.privileged_role_write).
--   (WP3-A15, exercise_name_key's member EXECUTE, is NOT revoked: a member's insert of a global +
--   approved exercise evaluates it under the member's role (idx_cx_library_name_key), so the
--   revoke refused coaches' and editors' publishing -- proven by harness EX05/EX06/EX08. Kept; pinned
--   by NK01. The function is pure and IMMUTABLE, so the grant exposes nothing.)
--   WP3-A12 (P4) platform_settings.marketplace_commission_rate was unvalidated text -> CHECK in [0, 1]
--     (NOT VALID); create-checkout also ignores an out-of-range value and passes Stripe a two-decimal
--     application_fee_percent (it charged 13% for a configured 12.5%).
--
-- Reversible: DROP the triggers and their functions below; ALTER TABLE public.platform_settings
-- DROP CONSTRAINT platform_settings_commission_rate_246; GRANT EXECUTE ON FUNCTION
-- public.audit_record_event(text,text,text,uuid,uuid,text,uuid,jsonb,text[]) TO authenticated;
-- re-apply 162's admin_update_user_name.

BEGIN;

DO $guard$
BEGIN
  IF to_regprocedure('public.audit_record_event(text,text,text,uuid,uuid,text,uuid,jsonb,text[])') IS NULL
     OR to_regprocedure('public.audit_mint_pseudonym(uuid)') IS NULL
     OR to_regprocedure('public.admin_update_user_name(uuid,text,text)') IS NULL
     OR to_regprocedure('public.is_content_editor()') IS NULL
     OR to_regprocedure('public.is_coach_profile(uuid)') IS NULL
     OR to_regprocedure('public.is_admin()') IS NULL
     OR to_regprocedure('public.admin_can(text,text)') IS NULL
     OR to_regclass('public.admin_role_capabilities') IS NULL
     OR to_regclass('public.platform_settings') IS NULL THEN
    RAISE EXCEPTION '246 needs 019, 039, 083, 113, 151, 153 and 162 first';
  END IF;
END
$guard$;

-- ── WP3-A1 · audit_record_event is server-only ───────────────────────────────────────────────
REVOKE ALL ON FUNCTION public.audit_record_event(text,text,text,uuid,uuid,text,uuid,jsonb,text[])
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.audit_record_event(text,text,text,uuid,uuid,text,uuid,jsonb,text[])
  TO service_role;
DO $one$
BEGIN
  -- Any other overload a member could still execute would reopen the hole.
  IF EXISTS (SELECT 1 FROM pg_proc p
              WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'audit_record_event'
                AND (has_function_privilege('authenticated', p.oid, 'EXECUTE')
                     OR has_function_privilege('anon', p.oid, 'EXECUTE'))) THEN
    RAISE EXCEPTION '246: an audit_record_event overload is still executable by members';
  END IF;
END
$one$;

-- ── WP3-B3 · a coach declines a pending relationship; it does not "cancel" it ────────────────
CREATE OR REPLACE FUNCTION public.relationship_coach_cannot_cancel_pending()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  -- Only the coach party acting for itself; a definer function acting for someone else, the
  -- service path and the client are untouched (203 carries their rules).
  IF v_uid IS NOT NULL AND v_uid = OLD.coach_id AND v_uid IS DISTINCT FROM OLD.client_id
     AND OLD.status = 'pending' AND NEW.status = 'cancelled' THEN
    RAISE EXCEPTION 'coach_client_relationships: a coach declines a pending relationship (rejected); it cannot cancel one it never coached'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.relationship_coach_cannot_cancel_pending() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_relationship_coach_cannot_cancel_pending ON public.coach_client_relationships;
CREATE TRIGGER trg_relationship_coach_cannot_cancel_pending
  BEFORE UPDATE OF status ON public.coach_client_relationships
  FOR EACH ROW EXECUTE FUNCTION public.relationship_coach_cannot_cancel_pending();

-- ── WP3-B2 · only a coach or a content editor puts an exercise into the global library ───────
CREATE OR REPLACE FUNCTION public.exercise_global_needs_coach_or_editor()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL OR public.is_content_editor() OR public.is_coach_profile(v_uid) THEN
    RETURN NEW;
  END IF;
  IF (NEW.visibility = 'global'
        AND (TG_OP = 'INSERT' OR OLD.visibility IS DISTINCT FROM 'global'))
     OR (NEW.submission_status = 'approved'
        AND (TG_OP = 'INSERT' OR OLD.submission_status IS DISTINCT FROM 'approved')) THEN
    RAISE EXCEPTION 'custom_exercises: only a coach or a content editor publishes to the global library'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.exercise_global_needs_coach_or_editor() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.exercise_global_needs_coach_or_editor() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_exercise_global_needs_coach_or_editor ON public.custom_exercises;
CREATE TRIGGER trg_exercise_global_needs_coach_or_editor
  BEFORE INSERT OR UPDATE OF visibility, submission_status ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.exercise_global_needs_coach_or_editor();

-- ── WP3-A4 · the admin capability matrix is audited ──────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.audit_admin_capabilities_246() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.admin_role IS NOT DISTINCT FROM OLD.admin_role
     AND NEW.area IS NOT DISTINCT FROM OLD.area AND NEW.verb IS NOT DISTINCT FROM OLD.verb THEN
    RETURN NEW;
  END IF;
  -- Configuration, not a person: the subject is the actor, as 241 records platform_settings.
  PERFORM public.audit_record_event(
    p_action            => 'admin_role_capabilities.' || lower(TG_OP),
    p_category          => 'admin_action',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym((SELECT auth.uid())),
    p_delta             => jsonb_build_object(
      'before', CASE WHEN TG_OP <> 'INSERT' THEN jsonb_build_object('admin_role', OLD.admin_role, 'area', OLD.area, 'verb', OLD.verb) END,
      'after',  CASE WHEN TG_OP <> 'DELETE' THEN jsonb_build_object('admin_role', NEW.admin_role, 'area', NEW.area, 'verb', NEW.verb) END));
  RETURN COALESCE(NEW, OLD);
END;
$$;
ALTER FUNCTION public.audit_admin_capabilities_246() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_admin_capabilities_246() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_audit_246_admin_role_capabilities ON public.admin_role_capabilities;
CREATE TRIGGER trg_audit_246_admin_role_capabilities
  AFTER INSERT OR UPDATE OR DELETE ON public.admin_role_capabilities
  FOR EACH ROW EXECUTE FUNCTION public.audit_admin_capabilities_246();

-- ── WP3-A9 / RR-1 · another member's name changes only through the audited rename ────────────
CREATE OR REPLACE FUNCTION public.admin_update_user_name(
  p_user_id    uuid,
  p_first_name text,
  p_last_name  text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_old_first text;
  v_old_last  text;
  v_changed   text[] := ARRAY[]::text[];
  v_pseudonym uuid;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF NOT public.admin_can('Users', 'update') THEN
    RAISE EXCEPTION 'not authorized' USING ERRCODE = '42501';
  END IF;

  -- Trim first, so '   ' cannot pass as a name.
  p_first_name := nullif(btrim(coalesce(p_first_name, '')), '');
  p_last_name  := nullif(btrim(coalesce(p_last_name,  '')), '');
  IF p_first_name IS NULL AND p_last_name IS NULL THEN
    RAISE EXCEPTION 'nothing to update: supply a first or last name' USING ERRCODE = '22023';
  END IF;
  IF length(p_first_name) > 100 OR length(p_last_name) > 100 THEN
    RAISE EXCEPTION 'name exceeds 100 characters' USING ERRCODE = '22023';
  END IF;

  SELECT first_name, last_name INTO v_old_first, v_old_last
    FROM public.user_profiles WHERE id = p_user_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'no such user' USING ERRCODE = '22023';
  END IF;

  -- 246 (RR-1): the only path by which a non-admin changes SOMEONE ELSE's name. The flag is
  -- transaction-local and lowered again straight after the write.
  PERFORM set_config('circle12.admin_rename', 'on', true);
  -- COALESCE means a NULL argument leaves that column alone, so this function can
  -- never blank a name it was not asked to change.
  UPDATE public.user_profiles
     SET first_name = coalesce(p_first_name, first_name),
         last_name  = coalesce(p_last_name,  last_name),
         updated_at = now()
   WHERE id = p_user_id;
  PERFORM set_config('circle12.admin_rename', '', true);

  IF p_first_name IS NOT NULL AND p_first_name IS DISTINCT FROM v_old_first THEN
    v_changed := array_append(v_changed, 'first_name');
  END IF;
  IF p_last_name IS NOT NULL AND p_last_name IS DISTINCT FROM v_old_last THEN
    v_changed := array_append(v_changed, 'last_name');
  END IF;

  -- A no-op write is not an admin action worth recording; recording it would pad
  -- the Security card's "permission changes" count with events that changed nothing.
  IF array_length(v_changed, 1) IS NULL THEN
    RETURN;
  END IF;

  v_pseudonym := public.audit_mint_pseudonym(p_user_id);

  PERFORM public.audit_record_event(
    p_action            => 'user_profiles.name.set',
    p_category          => 'admin_action',
    p_outcome           => 'success',
    p_subject_pseudonym => v_pseudonym,
    p_delta             => NULL,          -- values are identifying; see 162's header
    p_changed_columns   => v_changed
  );

  RAISE LOG 'admin_update_user_name: % updated % (%)',
    auth.uid(), p_user_id, array_to_string(v_changed, ',');
END;
$$;
ALTER FUNCTION public.admin_update_user_name(uuid, text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_update_user_name(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_user_name(uuid, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.profile_names_change_through_the_rename()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL OR v_uid = OLD.id OR public.is_admin()
     OR current_setting('circle12.admin_rename', true) = 'on' THEN
    RETURN NEW;
  END IF;
  IF NEW.first_name IS DISTINCT FROM OLD.first_name OR NEW.last_name IS DISTINCT FROM OLD.last_name THEN
    RAISE EXCEPTION 'user_profiles: another member''s name is changed only through admin_update_user_name'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.profile_names_change_through_the_rename() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.profile_names_change_through_the_rename() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_profile_names_change_through_the_rename ON public.user_profiles;
CREATE TRIGGER trg_profile_names_change_through_the_rename
  BEFORE UPDATE OF first_name, last_name ON public.user_profiles
  FOR EACH ROW EXECUTE FUNCTION public.profile_names_change_through_the_rename();


-- ── WP3-A12 · the marketplace commission rate is a number in [0, 1] ──────────────────────────
-- A negative rate silently dropped the platform fee; one above 1 broke every coaching checkout.
-- The admin app writes rate.toStringAsFixed(4) (platform_settings_service.dart). NOT VALID: a
-- stored out-of-range value on an existing database is not rewritten here (VALIDATE is an ops step
-- after a read of the live value); create-checkout ignores such a value and uses 10%.
ALTER TABLE public.platform_settings DROP CONSTRAINT IF EXISTS platform_settings_commission_rate_246;
ALTER TABLE public.platform_settings ADD CONSTRAINT platform_settings_commission_rate_246
  CHECK (CASE WHEN key = 'marketplace_commission_rate'
              THEN CASE WHEN value ~ '^[0-9]+(\.[0-9]+)?$' THEN value::numeric <= 1 ELSE false END
              ELSE true END) NOT VALID;

COMMIT;
