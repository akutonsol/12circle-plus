-- Migration 241. The security-relevant lifecycle writes the audit ledger did not see are audited,
-- through the one existing mechanism (audit_record_event + audit_mint_pseudonym).
-- (Phase 5 architecture review R3, finding R3-5.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["241"]. Adds trigger functions and AFTER row triggers only: no table,
-- column, policy, grant or data change. Depends on 142 (audit_events, audit_record_event),
-- 146 (audit_mint_pseudonym), 150/151 (delta + changed_columns, the 151 emitters this extends),
-- 147/150 (admin_set_user_role's own audit, which this must not duplicate), 213 (the relationship
-- status emitter as it now stands).
--
-- THE DEFECT (supabase/tests/local/audit_coverage_241_replay.sql; on 000-219 the A-rows FAIL)
--   151 audits three things, all AFTER UPDATE only: a coach_client_relationships /
--   coach_team_members STATUS change and a subscriptions status/plan_tier change. So:
--     * a relationship INSERTED already active (the webhook, the invite RPC, the service path)
--       and a relationship DELETED leave no record;
--     * a subscription INSERTED already active/trialing (an entitlement grant) and a subscription
--       DELETED leave no record;
--     * a payment's status moving pending -> paid / failed / refunded leaves no record;
--     * admin_role_assignments (the graded admin layer, 153) grant / change / revoke leave none;
--     * platform_settings (the marketplace commission rate every checkout reads) leaves none;
--     * a custom exercise being published / approved / unpublished leaves none;
--     * user_profiles.role changed on the service path (SQL editor, a service_role client) or born
--       privileged leaves none -- only admin_set_user_role() audits, and only itself.
--
-- THE FIX. Decision-free: the SAME write path, categories and pseudonymisation the existing
--   emitters use. Nothing about what 151's owner decisions B2/B3 already audit changes:
--     B2 (relationship STATUS transitions)  -- the existing AFTER UPDATE emitter is untouched; the
--        new trigger here fires on INSERT and DELETE only, so an UPDATE is never audited twice.
--     B3 (subscription entitlement)          -- likewise untouched; INSERT/DELETE only here. An
--        INSERT is audited only when it is born entitling (status active / trialing -- the set
--        client_plan() and has_coach_guided_access() treat as entitling).
--   admin_set_user_role() keeps emitting its own 'user_profiles.role.set' row; the new role
--   trigger skips exactly that path (the transaction-local circle12.privileged_role_write = 'on'
--   envelope only that function sets, still set while its UPDATE's AFTER triggers run), so a
--   sanctioned role change is audited ONCE.
--
--   Categories (A2's list, as 142 enumerates it):
--     relationship_change  coach_client_relationships INSERT / DELETE (B2's category)
--     billing_entitlement  subscriptions INSERT(entitling) / DELETE   (B3's category)
--     financial            payments status change / born non-pending / DELETE
--     admin_action         admin_role_assignments, platform_settings, custom_exercises
--                          publication, user_profiles.role outside admin_set_user_role
--   Deltas carry only non-PHI lifecycle values (status, plan_tier, kind, admin_role, the setting's
--   key/value, the exercise's publication columns, role) -- A6 §8.9 permits a delta for every one
--   of these categories; phi_correction is never used. Subjects are PSEUDONYMS minted by
--   audit_mint_pseudonym (A12 ruling 2), never raw ids. Actor/provenance are derived by
--   audit_record_event exactly as for every other row (grounded / system).
--   BEST-EFFORT (A3 sub-ruling 4): audit_record_event swallows its own failure, so an audit
--   failure never aborts the audited write.
--
--   custom_exercises: only the PUBLICATION columns (visibility, submission_status,
--   content_status, status, approved_at) are watched, and only a change that is a publication
--   act is recorded -- one that makes or keeps the row public (visibility 'global',
--   submission_status 'approved' or content_status approved/published, before or after), or one
--   made by someone other than the exercise's own coach (an admin, an editor, the service path).
--   A coach editing or submitting their own private draft is not an admin action and emits
--   nothing.
--
-- NOT DONE HERE (recorded, not decided):
--   * OD-28 -- auditing the cancellation fields (cancelled_at / cancelled_by / cancel_reason) is
--     an open owner decision; the relationship delta stays status-only.
--   * Whether a coach's own submission-for-review should also be audited (a category choice).
--
-- Rollback: DROP the nine triggers named trg_audit_241_* and the six functions audit_*_241().

BEGIN;

-- ── 1 · coach_client_relationships: INSERT and DELETE (UPDATE stays 151/213's) ─────────────
CREATE OR REPLACE FUNCTION public.audit_relationship_row_241() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.audit_record_event(
      p_action            => 'coach_client_relationships.insert',
      p_category          => 'relationship_change',
      p_outcome           => 'success',
      p_subject_pseudonym => public.audit_mint_pseudonym(NEW.client_id),
      p_delta             => jsonb_build_object('before', NULL,
                                                'after', jsonb_build_object('status', NEW.status)));
    RETURN NEW;
  END IF;
  PERFORM public.audit_record_event(
    p_action            => 'coach_client_relationships.delete',
    p_category          => 'relationship_change',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym(OLD.client_id),
    p_delta             => jsonb_build_object('before', jsonb_build_object('status', OLD.status),
                                              'after', NULL));
  RETURN OLD;
END;
$$;
ALTER FUNCTION public.audit_relationship_row_241() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_relationship_row_241() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_241_ccr_insert ON public.coach_client_relationships;
CREATE TRIGGER trg_audit_241_ccr_insert
  AFTER INSERT ON public.coach_client_relationships
  FOR EACH ROW EXECUTE FUNCTION public.audit_relationship_row_241();
DROP TRIGGER IF EXISTS trg_audit_241_ccr_delete ON public.coach_client_relationships;
CREATE TRIGGER trg_audit_241_ccr_delete
  AFTER DELETE ON public.coach_client_relationships
  FOR EACH ROW EXECUTE FUNCTION public.audit_relationship_row_241();

-- ── 2 · subscriptions: an entitling INSERT, and every DELETE (UPDATE stays 151's) ──────────
CREATE OR REPLACE FUNCTION public.audit_subscription_row_241() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status IS NULL OR NEW.status NOT IN ('active', 'trialing') THEN
      RETURN NEW;      -- not an entitlement yet; its later activation is 151's UPDATE row
    END IF;
    PERFORM public.audit_record_event(
      p_action            => 'subscriptions.insert',
      p_category          => 'billing_entitlement',
      p_outcome           => 'success',
      p_subject_pseudonym => public.audit_mint_pseudonym(NEW.user_id),
      p_delta             => jsonb_build_object('before', NULL,
                               'after', jsonb_build_object('status', NEW.status,
                                                           'plan_tier', NEW.plan_tier,
                                                           'kind', NEW.kind)));
    RETURN NEW;
  END IF;
  PERFORM public.audit_record_event(
    p_action            => 'subscriptions.delete',
    p_category          => 'billing_entitlement',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym(OLD.user_id),
    p_delta             => jsonb_build_object(
                             'before', jsonb_build_object('status', OLD.status,
                                                          'plan_tier', OLD.plan_tier,
                                                          'kind', OLD.kind),
                             'after', NULL));
  RETURN OLD;
END;
$$;
ALTER FUNCTION public.audit_subscription_row_241() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_subscription_row_241() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_241_subscription_insert ON public.subscriptions;
CREATE TRIGGER trg_audit_241_subscription_insert
  AFTER INSERT ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.audit_subscription_row_241();
DROP TRIGGER IF EXISTS trg_audit_241_subscription_delete ON public.subscriptions;
CREATE TRIGGER trg_audit_241_subscription_delete
  AFTER DELETE ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.audit_subscription_row_241();

-- ── 3 · payments: status changes (incl. born non-pending) and DELETE ──────────────────────
CREATE OR REPLACE FUNCTION public.audit_payment_status_241() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE v_before jsonb; v_after jsonb; v_user uuid;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status IS NOT DISTINCT FROM 'pending' THEN RETURN NEW; END IF;  -- checkout's open row
    v_before := NULL; v_after := jsonb_build_object('status', NEW.status, 'kind', NEW.kind);
    v_user := NEW.user_id;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;   -- split/ids only
    v_before := jsonb_build_object('status', OLD.status, 'kind', OLD.kind);
    v_after  := jsonb_build_object('status', NEW.status, 'kind', NEW.kind);
    v_user := NEW.user_id;
  ELSE
    v_before := jsonb_build_object('status', OLD.status, 'kind', OLD.kind); v_after := NULL;
    v_user := OLD.user_id;
  END IF;
  PERFORM public.audit_record_event(
    p_action            => 'payments.' || CASE TG_OP WHEN 'DELETE' THEN 'delete' ELSE 'status' END,
    p_category          => 'financial',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym(v_user),
    p_delta             => jsonb_build_object('before', v_before, 'after', v_after));
  RETURN COALESCE(NEW, OLD);
END;
$$;
ALTER FUNCTION public.audit_payment_status_241() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_payment_status_241() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_241_payment_status ON public.payments;
CREATE TRIGGER trg_audit_241_payment_status
  AFTER INSERT OR UPDATE OR DELETE ON public.payments
  FOR EACH ROW EXECUTE FUNCTION public.audit_payment_status_241();

-- ── 4 · admin_role_assignments and platform_settings: every write (admin_action) ──────────
CREATE OR REPLACE FUNCTION public.audit_admin_config_241() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE v_before jsonb; v_after jsonb; v_subject uuid;
BEGIN
  IF TG_TABLE_NAME = 'admin_role_assignments' THEN
    -- The subject is the member whose admin authority moved.
    v_before := CASE WHEN TG_OP <> 'INSERT' THEN jsonb_build_object('admin_role', OLD.admin_role) END;
    v_after  := CASE WHEN TG_OP <> 'DELETE' THEN jsonb_build_object('admin_role', NEW.admin_role) END;
    v_subject := CASE WHEN TG_OP = 'DELETE' THEN OLD.user_id ELSE NEW.user_id END;
    IF TG_OP = 'UPDATE' AND NEW.user_id IS NOT DISTINCT FROM OLD.user_id
       AND NEW.admin_role IS NOT DISTINCT FROM OLD.admin_role THEN
      RETURN NEW;                       -- granted_by / granted_at bookkeeping only
    END IF;
  ELSE
    -- platform_settings is configuration, not a person: the subject is the actor, exactly as
    -- 165's admin content write paths record it (NULL on the service path).
    v_before := CASE WHEN TG_OP <> 'INSERT' THEN jsonb_build_object('key', OLD.key, 'value', OLD.value) END;
    v_after  := CASE WHEN TG_OP <> 'DELETE' THEN jsonb_build_object('key', NEW.key, 'value', NEW.value) END;
    v_subject := (SELECT auth.uid());
    IF TG_OP = 'UPDATE' AND NEW.key IS NOT DISTINCT FROM OLD.key
       AND NEW.value IS NOT DISTINCT FROM OLD.value THEN
      RETURN NEW;                       -- updated_at only
    END IF;
  END IF;
  PERFORM public.audit_record_event(
    p_action            => TG_TABLE_NAME || '.' || lower(TG_OP),
    p_category          => 'admin_action',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym(v_subject),
    p_delta             => jsonb_build_object('before', v_before, 'after', v_after));
  RETURN COALESCE(NEW, OLD);
END;
$$;
ALTER FUNCTION public.audit_admin_config_241() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_admin_config_241() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_241_admin_role_assignments ON public.admin_role_assignments;
CREATE TRIGGER trg_audit_241_admin_role_assignments
  AFTER INSERT OR UPDATE OR DELETE ON public.admin_role_assignments
  FOR EACH ROW EXECUTE FUNCTION public.audit_admin_config_241();
DROP TRIGGER IF EXISTS trg_audit_241_platform_settings ON public.platform_settings;
CREATE TRIGGER trg_audit_241_platform_settings
  AFTER INSERT OR UPDATE OR DELETE ON public.platform_settings
  FOR EACH ROW EXECUTE FUNCTION public.audit_admin_config_241();

-- ── 5 · custom_exercises: publication acts only ───────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.audit_exercise_publication_241() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_old_public boolean := false;
  v_new_public boolean := false;
  v_owner uuid;
  v_before jsonb; v_after jsonb;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    v_old_public := OLD.visibility = 'global' OR OLD.submission_status = 'approved'
                    OR OLD.content_status IN ('approved', 'published');
    v_before := jsonb_build_object('visibility', OLD.visibility, 'submission_status', OLD.submission_status,
                                   'content_status', OLD.content_status, 'status', OLD.status,
                                   'approved_at', OLD.approved_at);
    v_owner := OLD.coach_id;
  END IF;
  IF TG_OP <> 'DELETE' THEN
    v_new_public := NEW.visibility = 'global' OR NEW.submission_status = 'approved'
                    OR NEW.content_status IN ('approved', 'published');
    v_after := jsonb_build_object('visibility', NEW.visibility, 'submission_status', NEW.submission_status,
                                  'content_status', NEW.content_status, 'status', NEW.status,
                                  'approved_at', NEW.approved_at);
    v_owner := NEW.coach_id;
  END IF;
  v_old_public := coalesce(v_old_public, false);
  v_new_public := coalesce(v_new_public, false);

  IF TG_OP = 'UPDATE' AND v_before IS NOT DISTINCT FROM v_after THEN
    RETURN NEW;                         -- no publication column moved
  END IF;
  -- A publication act: the row is or was public, or someone other than its own coach moved it.
  IF NOT (v_old_public OR v_new_public OR v_uid IS NULL OR v_uid IS DISTINCT FROM v_owner) THEN
    RETURN COALESCE(NEW, OLD);          -- a coach editing / submitting their own private draft
  END IF;
  IF TG_OP = 'INSERT' AND NOT v_new_public THEN
    RETURN NEW;                         -- a draft born private is not a publication act
  END IF;
  IF TG_OP = 'DELETE' AND NOT v_old_public THEN
    RETURN OLD;
  END IF;

  PERFORM public.audit_record_event(
    p_action            => 'custom_exercises.publication',
    p_category          => 'admin_action',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym(v_owner),
    p_delta             => jsonb_build_object('before', v_before, 'after', v_after));
  RETURN COALESCE(NEW, OLD);
END;
$$;
ALTER FUNCTION public.audit_exercise_publication_241() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_exercise_publication_241() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_241_exercise_publication ON public.custom_exercises;
CREATE TRIGGER trg_audit_241_exercise_publication
  AFTER INSERT OR UPDATE OR DELETE ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.audit_exercise_publication_241();

-- ── 6 · user_profiles.role outside admin_set_user_role() ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.audit_profile_role_241() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  -- admin_set_user_role() (147/150) emits its own row inside this envelope: do not repeat it.
  IF COALESCE(current_setting('circle12.privileged_role_write', true), 'off') = 'on' THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    -- A self-service sign-up is client / coach / vendor (enforce_profile_privilege); a profile
    -- BORN with any other role is a privilege grant.
    IF NEW.role IS NULL OR NEW.role IN ('client', 'coach', 'vendor') THEN RETURN NEW; END IF;
  ELSIF NEW.role IS NOT DISTINCT FROM OLD.role THEN
    RETURN NEW;
  END IF;
  PERFORM public.audit_record_event(
    p_action            => 'user_profiles.role.set',
    p_category          => 'admin_action',
    p_outcome           => 'success',
    p_subject_pseudonym => public.audit_mint_pseudonym(NEW.id),
    p_delta             => jsonb_build_object(
                             'before', CASE WHEN TG_OP = 'UPDATE' THEN jsonb_build_object('role', OLD.role) END,
                             'after',  jsonb_build_object('role', NEW.role)));
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.audit_profile_role_241() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_profile_role_241() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_241_profile_role ON public.user_profiles;
CREATE TRIGGER trg_audit_241_profile_role
  AFTER INSERT OR UPDATE OF role ON public.user_profiles
  FOR EACH ROW EXECUTE FUNCTION public.audit_profile_role_241();

COMMIT;
