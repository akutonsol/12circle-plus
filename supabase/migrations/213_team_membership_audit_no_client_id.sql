-- Migration 213. A team-membership status change is audited instead of failing.
-- (Core follow-up: audit_relationship_status_change on coach_team_members.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["213"]. Replaces one trigger function body; no trigger, policy,
-- grant or data change.
--
-- THE DEFECT (supabase/tests/local/followups_211_217_replay.sql, rows R01-R02)
--   151's audit_relationship_status_change() is the AFTER UPDATE trigger of BOTH
--   coach_client_relationships (trg_audit_ccr_status) and coach_team_members
--   (trg_audit_ctm_status). It picks the audit subject with one CASE expression:
--       CASE TG_TABLE_NAME WHEN 'coach_client_relationships' THEN NEW.client_id
--                          WHEN 'coach_team_members'         THEN NEW.coach_id END
--   PL/pgSQL resolves every NEW.<field> in the expression whichever branch is taken, and
--   coach_team_members has no client_id, so EVERY status change of a team membership fails:
--       ERROR: record "new" has no field "client_id"
--   The audit does not just go missing -- the UPDATE itself is rolled back. 151 recorded the
--   table as inert ("zero writers"); the invited -> active / ended transitions of the governed
--   team conversion (132/133) are therefore impossible the moment a writer appears.
--
-- THE FIX. Decision-free: the same subject per table, read only from the row of that table
--   (IF / ELSIF instead of one CASE), so each branch names only its own table's columns.
--   AUDITED SEMANTICS ARE UNCHANGED: same action (<table>.status), category
--   (relationship_change), outcome, subject (coach_client_relationships: client_id;
--   coach_team_members: coach_id, exactly as 151 chose), the same before/after status delta,
--   still nothing on a non-status change. SECURITY DEFINER, search_path, owner and grants as 151.
--
-- Reversible: re-run 151's CREATE OR REPLACE FUNCTION public.audit_relationship_status_change().

BEGIN;

CREATE OR REPLACE FUNCTION public.audit_relationship_status_change() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE v_subject uuid; v_ps uuid;
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;                      -- incidental metadata change: B2 excludes it
  END IF;

  -- The subject is the party whose relationship status moved (151's choice, per table).
  -- One branch per table: each names only the columns its own table has.
  IF TG_TABLE_NAME = 'coach_client_relationships' THEN
    v_subject := NEW.client_id;
  ELSIF TG_TABLE_NAME = 'coach_team_members' THEN
    v_subject := NEW.coach_id;
  END IF;
  v_ps := public.audit_mint_pseudonym(v_subject);

  PERFORM public.audit_record_event(
    p_action            => TG_TABLE_NAME || '.status',
    p_category          => 'relationship_change',
    p_outcome           => 'success',
    p_subject_pseudonym => v_ps,
    p_delta             => jsonb_build_object(
                             'before', jsonb_build_object('status', OLD.status),
                             'after',  jsonb_build_object('status', NEW.status)));
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.audit_relationship_status_change() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_relationship_status_change() FROM PUBLIC, anon;

COMMIT;
