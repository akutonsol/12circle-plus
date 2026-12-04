-- Migration 222. An event's capacity is enforced and its registration count is kept by the
-- database, where every registration is visible. (Phase 5 hardening, 2026-12-03: review R3-10, P2.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["222"]. Adds two trigger functions, two triggers on event_registrations,
-- one service-role function (event_seats_left) and a one-time recompute of the derived counter
-- events.current_registered. No policy or grant on a table changes.
-- Depends on: 001 (events, event_registrations), 138/205/214 (trg_registration_integrity: the
-- member's own INSERT; this file's triggers are separate and fire independently of them), 166
-- (records current_registered as an unmaintained counter). Pattern: 188 (class seats).
-- Paired code: create-checkout (event_capacity.mjs) asks event_seats_left() before opening a
-- Stripe session for a ticket -- deploy that build only AFTER this migration (without the function
-- the ticket checkout answers 503 "Could not start checkout", fail closed).
--
-- THE DEFECT (supabase/tests/local/hardening_220_223_replay.sql, rows C01-C08)
--   events.max_capacity is shown ("N spots left" / "Full", events_screen.dart:94-104, from
--   max_capacity - current_registered) but enforced NOWHERE: event_ticket_screen.dart _register
--   inserts whatever the count, create-checkout sells a ticket whatever the count, and nothing
--   writes current_registered (166's header: "an unmaintained counter"), so the card never says
--   "Full" and every event overbooks without limit.
--
-- THE RULE (decision-free; the app's own reading of the columns)
--   * A registration HOLDS A SEAT unless its status is 'cancelled' (or the 'canceled' spelling).
--     max_capacity NULL = no limit (the app shows no "spots left" then).
--   * BEFORE INSERT / UPDATE OF status: a SIGNED-IN member's registration that would newly hold a
--     seat is refused (42501, 'event is full') when the seats held -- counted over ALL
--     registrations, under a FOR UPDATE lock on the event row so two members cannot both take the
--     last seat -- already reach max_capacity.
--   * The SERVICE path (stripe-webhook's paid grant, auth.uid() NULL) is NOT refused: the money is
--     already taken, and what happens to a paid ticket for a full event (waitlist, refund) is the
--     owner's (NEW-EVENT-FULL). create-checkout refuses to open a session for a full event, which
--     leaves only sessions opened before the last seat went (Stripe sessions expire in 24 h).
--   * AFTER INSERT / UPDATE OF status, event_id / DELETE: events.current_registered := the seats
--     held. A one-time recompute brings every event into line now.
--   * event_seats_left(event) -> seats left (NULL = unlimited); service role only (create-checkout).
--
-- WHAT THIS DOES NOT DECIDE (owner, NEW-EVENT-FULL, OD-29 family): a waitlist for events, what to
-- do with a paid checkout that completes into a full event (refund / overbook / waitlist), and
-- whether a host may lower max_capacity below the seats already held (allowed; nobody is removed).
--
-- BEFORE APPLYING (authorized environment, read-only; does not block):
--   SELECT e.id, e.max_capacity, count(r.*) AS held FROM events e JOIN event_registrations r
--     ON r.event_id = e.id AND COALESCE(r.status,'') NOT IN ('cancelled','canceled')
--    WHERE e.max_capacity IS NOT NULL GROUP BY e.id HAVING count(r.*) > e.max_capacity;
--   (already-overbooked events stay as they are; nobody is removed.)
--
-- Reversible: DROP TRIGGER trg_event_registrations_seat ON public.event_registrations;
--             DROP TRIGGER trg_event_registrations_count ON public.event_registrations;
--             DROP FUNCTION public.event_registrations_take_seat();
--             DROP FUNCTION public.event_registrations_sync_count();
--             DROP FUNCTION public.event_seats_left(uuid);
--   (current_registered keeps its last computed values; nothing else to undo.)

BEGIN;

CREATE OR REPLACE FUNCTION public.event_registration_holds_seat(p_status text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$ SELECT COALESCE(p_status, '') NOT IN ('cancelled', 'canceled') $$;

REVOKE ALL ON FUNCTION public.event_registration_holds_seat(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.event_registrations_take_seat()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_capacity integer;
  v_held     integer;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RETURN NEW;                          -- the service path (paid grant): never refused here
  END IF;
  IF NOT public.event_registration_holds_seat(NEW.status) THEN
    RETURN NEW;                          -- cancelling holds no seat
  END IF;
  IF TG_OP = 'UPDATE' AND public.event_registration_holds_seat(OLD.status)
     AND NEW.event_id IS NOT DISTINCT FROM OLD.event_id THEN
    RETURN NEW;                          -- already holds its seat (e.g. check-in)
  END IF;

  SELECT max_capacity INTO v_capacity
    FROM public.events
   WHERE id = NEW.event_id
   FOR UPDATE;                           -- serialises the count per event
  IF NOT FOUND OR v_capacity IS NULL THEN
    RETURN NEW;                          -- unknown event (the FK reports it) or no limit
  END IF;

  SELECT count(*) INTO v_held
    FROM public.event_registrations r
   WHERE r.event_id = NEW.event_id
     AND public.event_registration_holds_seat(r.status)
     AND r.id IS DISTINCT FROM NEW.id;

  IF v_held >= v_capacity THEN
    RAISE EXCEPTION 'event is full' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.event_registrations_sync_count()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    UPDATE public.events e
       SET current_registered = (SELECT count(*) FROM public.event_registrations r
                                  WHERE r.event_id = e.id AND public.event_registration_holds_seat(r.status))
     WHERE e.id = OLD.event_id;          -- 0 rows when the event itself is being deleted (cascade)
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') AND (TG_OP = 'INSERT' OR NEW.event_id IS DISTINCT FROM OLD.event_id) THEN
    UPDATE public.events e
       SET current_registered = (SELECT count(*) FROM public.event_registrations r
                                  WHERE r.event_id = e.id AND public.event_registration_holds_seat(r.status))
     WHERE e.id = NEW.event_id;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.event_seats_left(p_event uuid)
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN e.max_capacity IS NULL THEN NULL
              ELSE GREATEST(e.max_capacity - (SELECT count(*) FROM public.event_registrations r
                                               WHERE r.event_id = e.id
                                                 AND public.event_registration_holds_seat(r.status))::int, 0)
         END
    FROM public.events e
   WHERE e.id = p_event;
$$;

REVOKE ALL ON FUNCTION public.event_registrations_take_seat() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.event_registrations_sync_count() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.event_seats_left(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.event_registration_holds_seat(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.event_seats_left(uuid) TO service_role;

DROP TRIGGER IF EXISTS trg_event_registrations_seat ON public.event_registrations;
CREATE TRIGGER trg_event_registrations_seat
  BEFORE INSERT OR UPDATE OF status, event_id ON public.event_registrations
  FOR EACH ROW EXECUTE FUNCTION public.event_registrations_take_seat();

DROP TRIGGER IF EXISTS trg_event_registrations_count ON public.event_registrations;
CREATE TRIGGER trg_event_registrations_count
  AFTER INSERT OR UPDATE OF status, event_id OR DELETE ON public.event_registrations
  FOR EACH ROW EXECUTE FUNCTION public.event_registrations_sync_count();

-- current_registered is derived; bring every event into line once.
UPDATE public.events e
   SET current_registered = s.held
  FROM (SELECT e2.id, (SELECT count(*) FROM public.event_registrations r
                        WHERE r.event_id = e2.id AND public.event_registration_holds_seat(r.status))::int AS held
          FROM public.events e2) s
 WHERE s.id = e.id AND e.current_registered IS DISTINCT FROM s.held;

COMMENT ON FUNCTION public.event_registrations_take_seat() IS
  'Migration 222 (R3-10): a signed-in member''s registration that would hold a seat is refused when the '
  'event''s max_capacity is reached, counted over every registration under a lock on the event row. '
  'The service path (paid grant) is not refused (owner: NEW-EVENT-FULL).';
COMMENT ON FUNCTION public.event_registrations_sync_count() IS
  'Migration 222 (R3-10): events.current_registered = registrations holding a seat (not cancelled).';
COMMENT ON FUNCTION public.event_seats_left(uuid) IS
  'Migration 222 (R3-10): seats left at an event (NULL = no limit). Service role only (create-checkout).';

COMMIT;
