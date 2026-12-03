-- Migration 203. A coach can never restore, alone, a coaching relationship the client
-- ended; relationship status changes follow a server-enforced state machine.
-- (Security closure phase 2 finding, review C F2 + review D D1/S1; owner authorization
-- 2026-12-02 for local implementation and testing only: "I authorize implementation and
-- local testing of: PROV_RELATIONSHIP_STATUS_TRANSITIONS v2 ... A coach must never be able
-- to unilaterally restore access that a client has ended." -- application to QA or
-- production NOT authorized; recording under MASTER_PRODUCT_DECISIONS.md section 2 is the
-- owner's.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["203"]. Numbered 203 after 202 so the sequence stays contiguous;
-- it depends on no migration after 113/192/193 (it adds one trigger on
-- coach_client_relationships and touches no data).
--
-- THE DEFECT (supabase/tests/local/relationship_transitions_203_replay.sql, on 000-202)
--   113's "relationship parties update" WITH CHECK lets the COACH write status 'active' on
--   any client-initiated row, from ANY earlier status. A coach whose client ended coaching
--   ('cancelled'), or whose request it once rejected, sets the row active again -- directly,
--   via an upsert, or by first writing 'pending' -- and regains every relationship-gated read
--   of the client's health data (check-ins, measurements, photos, PAR-Q, nutrition, ...).
--   In a race, a coach write waiting on the row lock overrides the client's just-committed
--   end. Either party can write 'suspended'. cancelled_at / cancelled_by are ordinary columns
--   a coach can rewrite, and the Stripe webhook reads cancelled_at to decide whether a late or
--   redelivered purchase re-activates a relationship.
--
-- THE RULE (one BEFORE UPDATE trigger; mirrors what the app writes):
--   * coach: pending -> active (approve a client's request; 113 already requires
--     initiated_by 'client'), pending -> rejected, pending -> cancelled, active -> cancelled.
--     A coach never re-activates anything and never touches 'suspended'.
--   * client: UNCHANGED -- decision 1 lets a client activate its own relationship (data
--     sharing), including restoring one it ended. That is a recorded owner policy and this
--     migration neither removes nor widens it; whether to keep it is a separate decision.
--     A client may also end a 'suspended' relationship (for a platform suspension, should
--     one ever exist).
--   * 'suspended' is set and lifted by the platform only (no party writes it either way).
--   * cancelled_at / cancelled_by are server-owned for signed-in callers: stamped when a row
--     becomes 'cancelled' (client / coach / platform), pinned otherwise. The service path
--     (the Stripe webhook, cancelled_by 'billing') keeps its own label.
--   * the service path and SECURITY DEFINER functions acting for someone else
--     (accept_coach_invite as the invitee, the webhook) are unchanged.
--
-- Reversible: DROP TRIGGER trg_relationship_transitions ON public.coach_client_relationships;
-- DROP FUNCTION public.enforce_relationship_transitions(); (touches no data).

BEGIN;
CREATE OR REPLACE FUNCTION public.enforce_relationship_transitions()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  -- S1: who ended it, and when, is the server's record. The service path (the Stripe webhook,
  -- cancelled_by 'billing') is trusted to label its own end; a signed-in caller is stamped.
  IF v_uid IS NULL THEN
    IF NEW.status = 'cancelled' AND OLD.status IS DISTINCT FROM 'cancelled' THEN
      NEW.cancelled_at := COALESCE(NEW.cancelled_at, now());
      NEW.cancelled_by := COALESCE(NEW.cancelled_by, 'system');
    END IF;
  ELSIF NEW.status = 'cancelled' AND OLD.status IS DISTINCT FROM 'cancelled' THEN
    NEW.cancelled_at := now();
    NEW.cancelled_by := CASE WHEN v_uid = OLD.client_id THEN 'client'
                             WHEN v_uid = OLD.coach_id THEN 'coach'
                             ELSE 'platform' END;
  ELSE
    NEW.cancelled_at := OLD.cancelled_at;
    NEW.cancelled_by := OLD.cancelled_by;
  END IF;
  IF v_uid IS NULL OR NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF v_uid IS DISTINCT FROM OLD.coach_id AND v_uid IS DISTINCT FROM OLD.client_id THEN
    RETURN NEW;      -- a definer function acting for someone else carries its own rule
  END IF;
  -- D1: the client may always end a suspended relationship.
  IF OLD.status = 'suspended' AND NEW.status = 'cancelled' AND v_uid = OLD.client_id THEN
    RETURN NEW;
  END IF;
  IF 'suspended' IN (OLD.status, NEW.status) THEN
    RAISE EXCEPTION 'coach_client_relationships: a suspension is set and lifted by the platform'
      USING ERRCODE = '42501';
  END IF;
  IF v_uid = OLD.coach_id AND v_uid IS DISTINCT FROM OLD.client_id
     AND NOT ((OLD.status = 'pending' AND NEW.status IN ('active', 'rejected', 'cancelled'))
           OR (OLD.status = 'active'  AND NEW.status = 'cancelled')) THEN
    RAISE EXCEPTION 'coach_client_relationships: a coach cannot move a relationship from % to %',
      OLD.status, NEW.status USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.enforce_relationship_transitions() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_relationship_transitions ON public.coach_client_relationships;
CREATE TRIGGER trg_relationship_transitions
  BEFORE UPDATE ON public.coach_client_relationships
  FOR EACH ROW EXECUTE FUNCTION public.enforce_relationship_transitions();
COMMIT;
