-- Migration 205. Event check-in is recorded by the event's host, never by the attendee.
-- (Scoring integrity, P4 finding F06 / P4-04.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["205"]. Replaces enforce_registration_integrity() (138) in place;
-- the trigger (trg_registration_integrity, BEFORE INSERT OR UPDATE) and the function's ACL
-- (139: no PUBLIC/anon EXECUTE) are unchanged by CREATE OR REPLACE.
--
-- THE DEFECT (supabase/tests/local/scoring_evidence_205_207_replay.sql, rows E01-E05, E08, E11)
--   event_registrations has one member write policy, "users manage own registrations" FOR ALL
--   USING (user_id = auth.uid()). 138's trigger freezes WHOSE registration it is, WHICH event,
--   the ticket credential and the payment fields -- but not attendance. So a member can:
--     * INSERT its own registration already checked_in_at = now(), status 'attended';
--     * UPDATE its own registration to checked in, or rewrite / remove the host's check-in;
--   and an event host can check ITSELF in at its own event. checked_in_at is the attendance
--   evidence the admin attendance metric (METRIC-14) counts and the field review E proposed
--   as the evidence for the event_attend award (+50): forgeable evidence is no evidence.
--
-- THE INTENDED WRITER (read from the code, not invented)
--   * The only app write of attendance is the host's: vendor_service.dart setCheckedIn sends
--     exactly { checked_in_at, status: 'attended' | 'registered' } under the policy
--     "vendors check in own event registrations" (events.vendor_id = auth.uid()). 138's own
--     header names check-in as "the vendor's legitimate operation".
--   * The member's only write is its registration INSERT (event_ticket_screen.dart _register,
--     status 'confirmed', no checked_in_at). The member never updates a registration.
--   * The server (stripe-webhook, service role) grants paid registrations; auth.uid() is NULL
--     there and this trigger returns at once, as before.
--
-- THE RULE (signed-in callers only; the service path is unchanged)
--   * INSERT: checked_in_at must be NULL and status must not be 'attended' (42501). Only the
--     member can INSERT (RLS), so this is exactly "nobody checks themselves in at INSERT".
--   * UPDATE: a change to checked_in_at, or a change of status into or out of 'attended', is
--     allowed only to the event's host (events.vendor_id = auth.uid()) and never on the host's
--     own registration (42501). Every other column keeps 138's rules; a member's other status
--     changes (e.g. 'cancelled') are untouched.
--   * Nothing else changes: no policy, no column, no grant. Existing rows are not re-checked.
--
-- BEFORE APPLYING (authorized environment, read-only): rows that a member checked in itself
-- cannot be told apart from host check-ins after the fact; to size the history,
--   SELECT count(*) FROM event_registrations r JOIN events e ON e.id = r.event_id
--    WHERE r.checked_in_at IS NOT NULL AND r.user_id = e.vendor_id;   -- self-checked-in hosts
-- Repairing history is owner decision R-RM3-01(g), not part of this migration.
--
-- Reversible: re-run 138's CREATE OR REPLACE FUNCTION public.enforce_registration_integrity().

-- APPLY ORDER (Phase 5 hardening, review R1-3): 214 redefines this function. This file REFUSES to run
-- once 214's body is in place (re-applying it would put paid-event self-registration back), and 214
-- refuses to run before this file.

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (review R1-3): migration 214 redefines this function after this file. Applied
  -- AFTER migration 214, this file would silently put back the older body and undo migration 214's fix.
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname = 'enforce_registration_integrity'
                AND p.prosrc LIKE '%214 (R2-F1)%') THEN
    RAISE EXCEPTION 'migration 205 must not be applied after migration 214: public.enforce_registration_integrity() already carries 214''s rule';
  END IF;
END
$order$;

CREATE OR REPLACE FUNCTION public.enforce_registration_integrity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                      -- internal / service-role path
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- A client may register. A client may not decide that the registration is
    -- paid for. This is K-04's originally recorded impact.
    NEW.paid       := false;
    NEW.payment_id := NULL;
    -- 205: nor that it attended. Attendance is the host's to record.
    IF NEW.checked_in_at IS NOT NULL OR NEW.status IS NOT DISTINCT FROM 'attended' THEN
      RAISE EXCEPTION
        'event_registrations: check-in is recorded by the event host, not at registration'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE. The vendor's legitimate operation is check-in: status and
  -- checked_in_at. Everything that decides WHOSE registration this is, WHICH
  -- event it belongs to, or WHETHER IT WAS PAID FOR is frozen.

  -- user_id is the whole of hosts_event_for()'s trust, and therefore the whole
  -- of event_attendee_profiles' authorization. This single check is what closes
  -- the §25 PII-harvesting path.
  IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION
      'event_registrations: user_id is immutable -- a registration cannot be reassigned to another user'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.event_id IS DISTINCT FROM OLD.event_id THEN
    RAISE EXCEPTION
      'event_registrations: event_id is immutable -- a registration cannot be moved between events'
      USING ERRCODE = '42501';
  END IF;

  -- qr_code is a bearer credential (DEFAULT encode(gen_random_bytes(16))).
  -- Same class as coach_client_relationships.invite_token in migration 113.
  IF NEW.qr_code IS DISTINCT FROM OLD.qr_code THEN
    RAISE EXCEPTION
      'event_registrations: qr_code is a bearer credential and is not client-rewritable'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.paid IS DISTINCT FROM OLD.paid
  OR NEW.payment_id IS DISTINCT FROM OLD.payment_id THEN
    RAISE EXCEPTION
      'event_registrations: paid/payment_id are set by the server, not by a client'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'event_registrations: id is immutable'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.registered_at IS DISTINCT FROM OLD.registered_at THEN
    NEW.registered_at := OLD.registered_at;
  END IF;

  -- 205: attendance (checked_in_at, and status into or out of 'attended') is written
  -- only by the event's host, and never on the host's own registration.
  IF NEW.checked_in_at IS DISTINCT FROM OLD.checked_in_at
  OR (NEW.status IS NOT DISTINCT FROM 'attended') <> (OLD.status IS NOT DISTINCT FROM 'attended') THEN
    IF v_uid = OLD.user_id
       OR NOT EXISTS (SELECT 1 FROM public.events e
                       WHERE e.id = OLD.event_id AND e.vendor_id = v_uid) THEN
      RAISE EXCEPTION
        'event_registrations: check-in is recorded by the event host, and not on their own registration'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

COMMENT ON FUNCTION public.enforce_registration_integrity() IS
  '138 + 205: a client cannot reassign, move, re-ticket or pay a registration; attendance '
  '(checked_in_at, status attended) is written only by the event host, never on its own registration.';

COMMIT;
