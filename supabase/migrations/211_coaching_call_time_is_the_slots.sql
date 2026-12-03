-- Migration 211. A client cannot move or stretch its booked coaching call: the call's time and
-- length are the slot's. (Core follow-up S-02, P3.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["211"]. Adds one BEFORE INSERT OR UPDATE trigger; changes no policy.
--
-- THE DEFECT (supabase/tests/local/followups_211_213_replay.sql, rows T01-T05)
--   187's coaching_calls_claim_slot re-stamps scheduled_at from the slot, but its trigger fires
--   only on INSERT and on UPDATE OF status, availability_slot_id, coach_id. The client's own
--   write policy ("Coach and client can see calls" / "calls_participant_access", FOR ALL,
--   client_id = auth.uid()) lets it UPDATE any other column of its call, so a client:
--     * rewrites scheduled_at of a booked call to any time it likes -- the coach's calendar
--       (coach_availability_screen.dart) and the client's home bar then show the client's time,
--       not the slot the coach offered;
--     * rewrites duration_minutes (a 30-minute check-in becomes 600 minutes);
--     * clears availability_slot_id and then sets any time: 187 skips slotless calls, and the
--       slot is released for someone else while the call stays live.
--   duration_minutes is also client-chosen at INSERT: 187 re-stamps the time, not the length.
--
-- THE INTENDED WRITERS (read from the code, not invented)
--   * booking_screen.dart _book inserts { availability_slot_id: slot, scheduled_at:
--     slot.slot_time, duration_minutes: slot.duration_minutes ?? 30, status: 'scheduled' } --
--     the slot's own time and length.
--   * The client's only UPDATE is the cancel (booking_screen.dart _cancelBooking:
--     { status: 'cancelled' }). No app path lets a client reschedule, re-length or re-slot a call;
--     rescheduling is cancel + book another slot.
--   * The coach's writes are not changed (206: "scheduled_at / notes / meeting_link writes"
--     stay the coach's).
--
-- THE RULE (signed-in callers only; the service path, auth.uid() NULL, is unchanged)
--   * INSERT by the call's client on a slot: duration_minutes is taken from the slot (the time
--     already is, 187). Nothing is refused; the app already sends the slot's own length.
--   * UPDATE by the call's client: scheduled_at, duration_minutes and availability_slot_id are
--     fixed (42501, in 206's style). Cancelling is unchanged.
--   * Unchanged: the coach's writes, 187's slot rules, 195's access check, 206's party and
--     status rules, every policy and grant. Existing rows are not re-checked or rewritten.
--
-- BEFORE APPLYING (authorized environment, read-only; neither blocks):
--   SELECT count(*) FROM coaching_calls c JOIN coach_availability s ON s.id = c.availability_slot_id
--    WHERE c.scheduled_at <> s.slot_time OR c.duration_minutes <> s.duration_minutes;
--
-- Reversible: DROP TRIGGER trg_coaching_calls_time_is_the_slots ON public.coaching_calls;
--             DROP FUNCTION public.coaching_calls_time_is_the_slots();

BEGIN;

CREATE OR REPLACE FUNCTION public.coaching_calls_time_is_the_slots()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_len integer;
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                      -- internal / service-role path
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF v_uid = NEW.client_id AND NEW.availability_slot_id IS NOT NULL THEN
      SELECT s.duration_minutes INTO v_len
        FROM public.coach_availability s
       WHERE s.id = NEW.availability_slot_id;
      IF FOUND AND v_len IS NOT NULL THEN
        NEW.duration_minutes := v_len;   -- the slot's length, as 187 takes the slot's time
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF v_uid = OLD.client_id
     AND (NEW.scheduled_at         IS DISTINCT FROM OLD.scheduled_at
       OR NEW.duration_minutes     IS DISTINCT FROM OLD.duration_minutes
       OR NEW.availability_slot_id IS DISTINCT FROM OLD.availability_slot_id) THEN
    RAISE EXCEPTION 'a booked call keeps its slot''s time and length; cancel it and book another time'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.coaching_calls_time_is_the_slots() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_coaching_calls_time_is_the_slots ON public.coaching_calls;
CREATE TRIGGER trg_coaching_calls_time_is_the_slots
  BEFORE INSERT OR UPDATE ON public.coaching_calls
  FOR EACH ROW EXECUTE FUNCTION public.coaching_calls_time_is_the_slots();

COMMENT ON FUNCTION public.coaching_calls_time_is_the_slots() IS
  '211: a client''s booked call takes its slot''s length at INSERT, and the client cannot change '
  'its scheduled_at, duration_minutes or availability_slot_id afterwards (cancel and re-book).';

COMMIT;
