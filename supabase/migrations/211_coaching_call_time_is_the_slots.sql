-- Migration 211. A client cannot move, stretch, re-type, unhook or re-cancel its booked
-- coaching call: the call's time and length are the slot's, and the client's only write is
-- cancelling a call that is still scheduled.
-- (Core follow-up S-02, P3; extended by scoring review 3, R3-D2 and R3-D3.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["211"]. Redefines 206's trigger function public.coaching_calls_parties()
-- IN FULL (every 206 rule kept) and adds no trigger, policy or grant.
--
-- THE DEFECT (supabase/tests/local/followups_211_217_replay.sql, rows T01-T05, T11-T13)
--   187's coaching_calls_claim_slot re-stamps scheduled_at from the slot, but fires only on
--   INSERT and on UPDATE OF status, availability_slot_id, coach_id; 206 fixed the parties and
--   the status a client may set, not WHEN the call is. The client's write policy ("Coach and
--   client can see calls" / "calls_participant_access", FOR ALL, client_id = auth.uid()) lets it
--   UPDATE any other column of its call. So a client:
--     * rewrites scheduled_at to any time it likes (R3-D2, S-02) -- the coach's calendar and the
--       client's home bar then show the client's time, not the slot the coach offered;
--     * rewrites duration_minutes (a 30-minute check-in becomes 600 minutes) and call_type;
--     * sets availability_slot_id = NULL and then any time (R3-D2 repro R01, repeatable):
--       187 skips slotless calls, the slot is released for someone else, and the call stays a
--       live 'scheduled' call outside every offered slot; or moves it onto another free slot;
--     * cancels a call the coach already marked 'completed' (R3-D3): 206 let a client change
--       its status to 'cancelled' from ANY status, and 187's sync trigger then reopens the
--       slot (is_booked = false) of a call that took place.
--   duration_minutes is also client-chosen at INSERT: 187 re-stamps the time, not the length.
--
-- THE INTENDED WRITERS (read from the code, not invented)
--   * booking_screen.dart _book inserts { availability_slot_id: slot, scheduled_at:
--     slot.slot_time, duration_minutes: slot.duration_minutes ?? 30, call_type: slot.type,
--     status: 'scheduled' } -- the slot's own time, length and type.
--   * The client's only UPDATE is the cancel (booking_screen.dart _cancelBooking:
--     { status: 'cancelled' } filtered .eq('status','scheduled')). No app path lets a client
--     reschedule, re-length, re-type or re-slot a call; rescheduling is cancel + book again.
--   * The coach's writes: coach_availability_screen.dart _cancelSession ({ status: 'cancelled' }
--     on a scheduled call); 206 kept the coach's scheduled_at / notes / meeting_link writes and
--     its call creation for an active client. None of that changes here.
--
-- THE RULE (signed-in callers only; the service path, auth.uid() NULL, is unchanged)
--   INSERT  (206, unchanged) client_id <> coach_id; a call the CLIENT inserts is on a slot and
--           'scheduled'. NEW: such a call takes the slot's duration_minutes (as 187 takes its
--           time). Nothing more is refused; the app already sends the slot's own length.
--   UPDATE  (206, unchanged) client_id and coach_id are immutable.
--           NEW (R3-D2/S-02): when the caller is the call's client and not its coach,
--           availability_slot_id (including -> NULL), scheduled_at, duration_minutes and
--           call_type are fixed (42501).
--           (206) the client may change status only to 'cancelled'; NEW (R3-D3): and only
--           from 'scheduled' (42501 otherwise).
--   Unchanged: the coach's writes, 187's slot rules, 195's access check, every policy and grant.
--   Existing rows are not re-checked or rewritten.
--
-- A legacy self-call (client_id = coach_id; 206 refuses new ones) keeps 206's status rule and is
-- treated as the coach's for the time fields.
--
-- BEFORE APPLYING (authorized environment, read-only; neither blocks):
--   SELECT count(*) FROM coaching_calls c JOIN coach_availability s ON s.id = c.availability_slot_id
--    WHERE c.scheduled_at <> s.slot_time OR c.duration_minutes <> s.duration_minutes;
--   SELECT count(*) FROM coaching_calls WHERE availability_slot_id IS NULL AND status = 'scheduled';
--
-- PHASE 5 HARDENING (2026-12-03, review R1-6 / R1-7 / R1-3; rows T14-T16 of the same harness):
--   * meeting_link is the coach's: a client UPDATE of it is refused 42501 like the time fields
--     (R1-6, dormant until OD-35 opens JOIN on meeting_link: a client could otherwise plant a
--     phishing link the coach then opens). No app path lets a client write it.
--     `notes` is NOT frozen: no app path writes it as the client either (grep: booking_screen.dart,
--     checkin_screen.dart and home_screen.dart only read coaching_calls), but row T08 pins a
--     client's notes write as a positive control; freezing notes is left to the lead/owner.
--   * a client INSERT takes call_type from the slot (R1-7), exactly as the app derives it
--     (booking_screen.dart _book: `slot['type'] ?? 'check_in'`).
--   * APPLY ORDER (R1-3): this file redefines 206's trigger function and adds no trigger, so on a
--     database without 206 it would leave a function nothing calls. It now REFUSES unless 206's
--     trigger trg_coaching_calls_parties is present and enabled; and 206 refuses once this file's
--     rule is in place (applying 206 afterwards would silently revert it).
--
-- Reversible: re-run 206's CREATE OR REPLACE FUNCTION public.coaching_calls_parties()
-- (206's own order guard refuses while this body is live: drop the guard's marker by replacing
-- the function first, i.e. run 206's CREATE OR REPLACE FUNCTION statement alone).

BEGIN;

DO $order$
BEGIN
  IF to_regprocedure('public.coaching_calls_parties()') IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_trigger
                     WHERE tgrelid = 'public.coaching_calls'::regclass
                       AND tgname = 'trg_coaching_calls_parties' AND NOT tgisinternal
                       AND tgenabled IN ('O', 'A')) THEN
    RAISE EXCEPTION 'migration 211 requires migration 206 (trg_coaching_calls_parties) to be applied first';
  END IF;
END
$order$;

CREATE OR REPLACE FUNCTION public.coaching_calls_parties()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_len integer;
  v_type text;
BEGIN
  IF v_uid IS NULL THEN
    RETURN NEW;                      -- internal / service-role path
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.client_id IS NOT DISTINCT FROM NEW.coach_id THEN
      RAISE EXCEPTION 'a coaching call needs a coach and a different client'
        USING ERRCODE = '42501';
    END IF;
    IF v_uid = NEW.client_id THEN
      IF NEW.availability_slot_id IS NULL THEN
        RAISE EXCEPTION 'a client books one of the coach''s offered times'
          USING ERRCODE = '42501';
      END IF;
      IF NEW.status IS DISTINCT FROM 'scheduled' THEN
        RAISE EXCEPTION 'a booked call starts as scheduled'
          USING ERRCODE = '42501';
      END IF;
      -- 211: the slot's length, as 187 takes the slot's time. (Every member reads slots:
      -- 118 "members read availability".)
      SELECT s.duration_minutes, s.type INTO v_len, v_type
        FROM public.coach_availability s
       WHERE s.id = NEW.availability_slot_id;
      IF FOUND AND v_len IS NOT NULL THEN
        NEW.duration_minutes := v_len;
      END IF;
      -- Phase 5 (R1-7): and the slot's type, as the app derives it (slot.type ?? 'check_in').
      IF FOUND THEN
        NEW.call_type := COALESCE(v_type, 'check_in');
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.client_id IS DISTINCT FROM OLD.client_id
  OR NEW.coach_id  IS DISTINCT FROM OLD.coach_id THEN
    RAISE EXCEPTION 'the parties to a coaching call cannot be changed'
      USING ERRCODE = '42501';
  END IF;

  -- 211 (R3-D2 / S-02): when the call is, how long and what kind is the slot's, not the client's.
  IF v_uid = OLD.client_id AND v_uid IS DISTINCT FROM OLD.coach_id
     AND (NEW.availability_slot_id IS DISTINCT FROM OLD.availability_slot_id
       OR NEW.scheduled_at         IS DISTINCT FROM OLD.scheduled_at
       OR NEW.duration_minutes     IS DISTINCT FROM OLD.duration_minutes
       OR NEW.call_type            IS DISTINCT FROM OLD.call_type) THEN
    RAISE EXCEPTION 'a booked call keeps its slot''s time, length and type; cancel it and book another time'
      USING ERRCODE = '42501';
  END IF;
  -- Phase 5 (R1-6): the meeting link is the coach's to set.
  IF v_uid = OLD.client_id AND v_uid IS DISTINCT FROM OLD.coach_id
     AND NEW.meeting_link IS DISTINCT FROM OLD.meeting_link THEN
    RAISE EXCEPTION 'a call''s meeting link is set by the coach'
      USING ERRCODE = '42501';
  END IF;

  IF v_uid = OLD.client_id AND NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status IS DISTINCT FROM 'cancelled' THEN
      RAISE EXCEPTION 'a client can only cancel its call; the coach records what happened'
        USING ERRCODE = '42501';
    END IF;
    -- 211 (R3-D3): only a call that is still scheduled is the client's to cancel.
    IF OLD.status IS DISTINCT FROM 'scheduled' THEN
      RAISE EXCEPTION 'only a scheduled call can be cancelled by its client'
        USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.coaching_calls_parties() FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.coaching_calls_parties() IS
  '206: a call has two different parties, fixed for its life; a client inserts only a scheduled '
  'call on one of the coach''s slots. 211: that call takes the slot''s length and type; its client cannot '
  'change its slot, time, length, type or meeting link, and may change its status only from scheduled to cancelled.';

COMMIT;
