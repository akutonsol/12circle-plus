-- Migration 206. A coaching call has two different parties; a client books it the way the app
-- books it; the parties are fixed; and a client cannot attest that its call took place.
-- (Scoring integrity, P4 finding F07 / P4-03.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["206"]. Adds one BEFORE INSERT OR UPDATE trigger; changes no policy.
--
-- THE DEFECT (supabase/tests/local/scoring_evidence_205_207_replay.sql, rows C01-C07, C12, C16, C17)
--   coaching_calls' write policies are "calls_participant_access" / "Coach and client can see
--   calls" FOR ALL USING (client_id = auth.uid() OR (coach_id = auth.uid() AND
--   is_active_coach_of(client_id))). 195's trigger requires Coach-Guided access for a client
--   booking -- but skips the check when the caller is ALSO the coach. So:
--     * a member with no coach inserts calls with ITSELF as the coach, already 'completed'
--       (P4 F07: +15 book_session and +25 attend_session per call, any number of calls);
--     * the same in the app's exact booking shape ('scheduled', on a slot): any member can
--       offer ITSELF slots ("Coaches manage own availability" FOR ALL has no role check) and
--       book them as its own client; a coach can book its own slots as its own client;
--     * a client with access inserts calls that already took place, or at any time it likes
--       outside the coach's offered slots;
--     * a client UPDATEs its own call to 'completed' (self-attested attendance), re-opens a
--       cancelled call, or re-targets the call at itself or at any other account (coach_id is
--       client-writable on UPDATE; 195's check is INSERT-only), which then lands on that
--       account's calendar through "authoring coach reads own coaching calls".
--
-- THE INTENDED WRITERS (read from the code, not invented)
--   * Booking is the client's: booking_screen.dart _book inserts { client_id: me,
--     coach_id: my coach, availability_slot_id: the slot, scheduled_at: the slot's time,
--     status: 'scheduled' } -- always a slot, always 'scheduled'. No other app path inserts.
--   * Cancelling is either party's: booking_screen.dart _cancelBooking (client) and
--     coach_availability_screen.dart _cancelSession (coach) both send { status: 'cancelled' }
--     filtered on status = 'scheduled'.
--   * 195's header: "Calls the coach or the server create are unaffected (their own policies
--     govern them)" -- a coach may create a call for its ACTIVE client (RLS), with any shape.
--   * No app path changes client_id or coach_id, and no app path marks a call 'completed'.
--
-- THE RULE (signed-in callers only; the service path, auth.uid() NULL, is unchanged)
--   * INSERT: client_id <> coach_id (a call with oneself is refused for everyone, 42501).
--     A call the CLIENT inserts must be on one of the coach's slots (availability_slot_id NOT
--     NULL; 187's claim_slot trigger already proves the slot is that coach's and free) and
--     'scheduled' (42501). The coach's own inserts keep their current shape.
--   * UPDATE: client_id and coach_id are immutable (42501). The client may change its call's
--     status only to 'cancelled' (42501 otherwise): attendance ('completed', or anything
--     else) is the coach's to record, and a cancelled call is not re-opened by the client.
--   * Unchanged: scheduled_at / notes / meeting_link writes, the slot rules (187), Coach-Guided
--     access (195), every policy and grant. Existing rows are not re-checked.
--
-- WHAT THIS DOES NOT DECIDE (owner, R-RM3-01): whether attend_session (never called by the
-- app) may award at all, and whether book_session is once per slot or once per call. With this
-- migration a client's calls are bounded by its own coach's offered slots.
--
-- BEFORE APPLYING (authorized environment, read-only):
--   SELECT count(*) FROM coaching_calls WHERE client_id = coach_id;          -- self-calls
--   SELECT count(*) FROM coaching_calls WHERE availability_slot_id IS NULL;  -- slotless calls
-- Neither blocks: existing rows stay; a self-call can still be cancelled by its owner.
--
-- Reversible: DROP TRIGGER trg_coaching_calls_parties ON public.coaching_calls;
--             DROP FUNCTION public.coaching_calls_parties();

-- Note (integration review 5, F3): migration 209 adds trg_coaching_calls_parties_fixed, a narrower
-- backstop for the same parties rule (so 209 is safe without 206). With both present this trigger
-- answers first. Rolling back 206 leaves 209's backstop in force for coach_id/client_id changes.

-- APPLY ORDER (Phase 5 hardening, review R1-3): 211 redefines this trigger function. This file
-- REFUSES to run once 211's body is in place (re-applying it would revert 211 without a word), and 211
-- refuses to run before this file (it would leave a function no trigger calls).

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (review R1-3): migration 211 redefines this function after this file. Applied
  -- AFTER migration 211, this file would silently put back the older body and undo migration 211's fix.
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname = 'coaching_calls_parties'
                AND p.prosrc LIKE '%211 (R3-D2%') THEN
    RAISE EXCEPTION 'migration 206 must not be applied after migration 211: public.coaching_calls_parties() already carries 211''s rule';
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
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.client_id IS DISTINCT FROM OLD.client_id
  OR NEW.coach_id  IS DISTINCT FROM OLD.coach_id THEN
    RAISE EXCEPTION 'the parties to a coaching call cannot be changed'
      USING ERRCODE = '42501';
  END IF;
  IF v_uid = OLD.client_id
     AND NEW.status IS DISTINCT FROM OLD.status
     AND NEW.status IS DISTINCT FROM 'cancelled' THEN
    RAISE EXCEPTION 'a client can only cancel its call; the coach records what happened'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.coaching_calls_parties() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_coaching_calls_parties ON public.coaching_calls;
CREATE TRIGGER trg_coaching_calls_parties
  BEFORE INSERT OR UPDATE ON public.coaching_calls
  FOR EACH ROW EXECUTE FUNCTION public.coaching_calls_parties();

COMMENT ON FUNCTION public.coaching_calls_parties() IS
  '206: a call has two different parties, fixed for its life; a client inserts only a scheduled '
  'call on one of the coach''s slots and may change its status only to cancelled.';

COMMIT;
