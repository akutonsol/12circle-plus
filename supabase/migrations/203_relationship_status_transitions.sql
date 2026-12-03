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
-- it depends on no migration after 113/192 (it adds one trigger on coach_client_relationships and
-- touches no data). Independent review A (A-12) applied it on QA's declared state (000-181 + 187-192,
-- without 182-186 or 193): it applies cleanly there; the in-repo harness reads 193's activated_by in
-- one row, so it runs only on 000-193+ (an adapted copy passes 35/35 on the QA-declared state).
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
-- THE RULE (one BEFORE INSERT OR UPDATE trigger; mirrors what the app writes):
--   * coach: pending -> active (approve a client's request; 113 already requires
--     initiated_by 'client'), pending -> rejected, pending -> cancelled, active -> cancelled.
--     A coach never re-activates anything and never touches 'suspended'.
--   * client: UNCHANGED -- decision 1 lets a client activate its own relationship (data
--     sharing), including restoring one it ended. That is a recorded owner policy and this
--     migration neither removes nor widens it; whether to keep it is a separate decision.
--     A client may also end a 'suspended' relationship (for a platform suspension, should
--     one ever exist).
--   * 'suspended' is set and lifted by the platform only (no party writes it either way).
--   * the cancellation record (cancelled_at, cancelled_by, cancel_reason, cancel_reason_custom)
--     is server-owned: a signed-in caller never supplies it on INSERT; it is stamped when a row
--     becomes 'cancelled' (client / coach / platform), pinned otherwise, and cleared when a row
--     leaves 'cancelled'. The service path (the Stripe webhook, 'billing') labels its own end; a
--     time or label it does not supply is the server's (now(), 'system') -- never a stale value.
--     (Revised after independent review E, E1/E8, before any application.)
--   * the service path and SECURITY DEFINER functions acting for someone else
--     (accept_coach_invite as the invitee, the webhook) are unchanged.
--
-- Reversible: DROP TRIGGER trg_relationship_transitions ON public.coach_client_relationships;
-- DROP FUNCTION public.enforce_relationship_transitions(); (touches no data).
-- ROLL BACK 204 FIRST (and redeploy a stripe-webhook build that does not call it): 204 relies on this
-- trigger to stamp and pin the end record, and nothing in the catalog stops 203 being dropped under a
-- live 204 (review A, A-12).

BEGIN;
CREATE OR REPLACE FUNCTION public.enforce_relationship_transitions()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  -- The cancellation record (cancelled_at / cancelled_by / cancel_reason[_custom]) is the
  -- server's. The Stripe webhook reads cancelled_at to decide whether a purchase may bring a
  -- relationship back, so no party may plant, keep or rewrite it.
  IF TG_OP = 'INSERT' THEN
    -- Independent review E, E1: a signed-in caller never supplies it on a new row (a coach
    -- inserted a pending row already carrying an old end time labelled 'client').
    IF v_uid IS NOT NULL THEN
      NEW.cancelled_at := NULL; NEW.cancelled_by := NULL;
      NEW.cancel_reason := NULL; NEW.cancel_reason_custom := NULL;
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.status = 'cancelled' AND OLD.status IS DISTINCT FROM 'cancelled' THEN
    IF v_uid IS NULL THEN
      -- The service path labels its own end (the webhook writes 'billing' and a time); a time or
      -- label it did not supply is the server's -- never a stale value left on the row (E1).
      IF NEW.cancelled_at IS NOT DISTINCT FROM OLD.cancelled_at THEN NEW.cancelled_at := now(); END IF;
      IF NEW.cancelled_by IS NOT DISTINCT FROM OLD.cancelled_by THEN NEW.cancelled_by := 'system'; END IF;
    ELSE
      NEW.cancelled_at := now();
      NEW.cancelled_by := CASE WHEN v_uid = OLD.client_id THEN 'client'
                               WHEN v_uid = OLD.coach_id THEN 'coach'
                               ELSE 'platform' END;
      -- the party ending it writes its own reason (the app's cancelCoach), as before
    END IF;
  ELSIF OLD.status = 'cancelled' AND NEW.status IS DISTINCT FROM 'cancelled' THEN
    -- Leaving 'cancelled' (decision 1 restore, a paid re-activation): the old end no longer
    -- describes the row, and must not be carried into a later end (E1).
    NEW.cancelled_at := NULL; NEW.cancelled_by := NULL;
    NEW.cancel_reason := NULL; NEW.cancel_reason_custom := NULL;
  ELSIF v_uid IS NOT NULL THEN
    NEW.cancelled_at := OLD.cancelled_at; NEW.cancelled_by := OLD.cancelled_by;
    -- E8: nor can either party rewrite the reason afterwards.
    NEW.cancel_reason := OLD.cancel_reason; NEW.cancel_reason_custom := OLD.cancel_reason_custom;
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
  BEFORE INSERT OR UPDATE ON public.coach_client_relationships
  FOR EACH ROW EXECUTE FUNCTION public.enforce_relationship_transitions();
COMMIT;
