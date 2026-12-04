-- Migration 214. A member cannot register itself for a PAID event without paying.
-- (Payment review 2, R2-F1, P1.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["214"]. Redefines enforce_registration_integrity() (138, then 205)
-- IN FULL -- every 138 and 205 rule kept -- and adds one refusal to its INSERT branch. No
-- trigger, policy, grant or data change.
--
-- THE DEFECT (supabase/tests/local/followups_211_217_replay.sql, rows E01-E02)
--   event_registrations' member policy is 001's "users manage own registrations" FOR ALL USING
--   (user_id = auth.uid()). 138/205's trigger forces paid = false and payment_id = NULL on a
--   member's INSERT, but lets the INSERT through: any member inserts a registration for a PAID
--   event and holds a ticket (the event's attendee list, check-in, event_registrations-based
--   counts) without ever paying. paid = false is recorded, but the host's attendee list
--   (vendor_service.dart getRegistrations) did not even read `paid`.
--
-- THE INTENDED WRITERS (read from the code, not invented)
--   * Free event: event_ticket_screen.dart _register inserts { event_id, user_id, qr_code,
--     status: 'confirmed' } as the member -- unchanged.
--   * Paid event: create-checkout (kind event_ticket) -> Stripe -> stripe-webhook
--     checkout_fulfilment.mjs upserts the registration with paid = true on the SERVICE path
--     (auth.uid() NULL), which this trigger has always let through -- unchanged.
--
-- THE RULE: a signed-in INSERT for an event that is not free (is_free IS FALSE; Phase 5, R1-5: NULL reads as free) is refused
--   42501. is_free alone decides, exactly as the paid path decides it: create-checkout answers
--   400 "Event is free -- no payment needed" for is_free = true whatever the price, and the app
--   (event_ticket_screen.dart) offers "Register" on is_free. Refusing is_free = true with a
--   price > 0 here would leave such an event with no way in at all. Events are readable by every signed-in member ("all read
--   events"), so the check sees the event the member names. An unknown event_id is left to the
--   foreign key. UPDATE rules and the service path are unchanged; existing rows are not touched.
--
-- BEFORE APPLYING (authorized environment, read-only; does not block):
--   SELECT count(*) FROM event_registrations r JOIN events e ON e.id = r.event_id
--    WHERE e.is_free IS NOT TRUE AND r.paid IS NOT TRUE;
--   SELECT count(*) FROM events WHERE is_free AND COALESCE(price,0) > 0;   -- inconsistent rows
--   (existing unpaid registrations on paid events stay; what to do with them is the owner's.)
--
-- PHASE 5 HARDENING (2026-12-03, review R1-5 / R1-3; row E04 of the same harness):
--   * the refusal is now `is_free IS FALSE`, not `IS NOT TRUE`. An event whose is_free is NULL is
--     read as FREE by the app (event_ticket_screen.dart / events_screen.dart `is_free ?? true`,
--     and the column DEFAULT is true), and create-checkout will not sell it a ticket either
--     (`if (ev.is_free)` is false for NULL, but its price is then usually 0 -> 400 "Event has no
--     price"); refusing it left such an event with no way in at all. Decision-free: the same
--     reading as the app and the column default.
--   * NOT DONE (owner): a CHECK (is_free OR price > 0) needs a read of live rows first
--     (SELECT count(*) FROM events WHERE is_free IS NOT TRUE AND COALESCE(price,0) <= 0;) and
--     the vendor form's blank price -> 0 is the app engineer's (vendor_portal_screen.dart).
--   * APPLY ORDER (R1-3): REFUSES unless 138's trigger trg_registration_integrity is present and
--     enabled and 205's body is in place (this file restates 205 in full; 205 refuses once this
--     body is live, because re-applying it would put paid-event self-registration back).
--
-- Reversible: re-run 205's CREATE OR REPLACE FUNCTION public.enforce_registration_integrity()
-- (that statement alone: 205's order guard refuses while this body is live).

BEGIN;

DO $order$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger
                  WHERE tgrelid = 'public.event_registrations'::regclass
                    AND tgname = 'trg_registration_integrity' AND NOT tgisinternal
                    AND tgenabled IN ('O', 'A'))
     OR NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                     WHERE n.nspname = 'public' AND p.proname = 'enforce_registration_integrity'
                       AND p.prosrc LIKE '%205: nor that it attended%') THEN
    RAISE EXCEPTION 'migration 214 requires migration 205 (enforce_registration_integrity with 205''s rules, trg_registration_integrity) to be applied first';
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
    -- 214 (R2-F1): a signed-in member registers itself only for a FREE event. A paid event's
    -- registration is the webhook's (service path, above) once Stripe confirms the payment.
    IF EXISTS (SELECT 1 FROM public.events e
                WHERE e.id = NEW.event_id
                  AND e.is_free IS FALSE) THEN   -- Phase 5 (R1-5): NULL reads as free, as in the app
      RAISE EXCEPTION
        'event_registrations: a paid event is registered through checkout, not directly'
        USING ERRCODE = '42501';
    END IF;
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
  '138 + 205 + 214: a client cannot reassign, move, re-ticket or pay a registration, and registers '
  'itself only for a free event; attendance (checked_in_at, status attended) is written only by the '
  'event host, never on its own registration.';

COMMIT;
