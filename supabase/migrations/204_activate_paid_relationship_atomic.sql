-- Migration 204. A paid checkout activates a coaching relationship in ONE statement, so a
-- client's end that commits while the purchase is being processed can never be overwritten.
-- (Independent review F, F4, 2026-12-02; drafted as cplus-run PROV-WEBHOOK-ACTIVATE, integrated
-- locally in security closure phase 4, 2026-12-03.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["204"]. Depends on 203 (whose trigger stamps, pins and clears the
-- cancellation record this function reads) and must be applied BEFORE the stripe-webhook build
-- that calls it is deployed: that build has no fallback to the old two-request path, so on a
-- database without this function every paid coaching checkout answers 500 and Stripe retries
-- until the function exists.
--
-- THE DEFECT (supabase/tests/local/webhook_activation_204_replay.sh, EVIDENCE row)
--   stripe-webhook read the relationship (status, cancelled_at), decided in JS, then upserted
--   status='active' unconditionally -- two PostgREST requests. A client end committed between
--   them was overwritten: the row came back 'active' for the coach (full relationship-gated
--   access to the client's health data), and 203's "leaving cancelled clears the record" erased
--   the client's end time, actor and reason. Not coach-triggerable (Stripe decides delivery
--   timing), but nobody would ever see that the client had ended it.
--
-- THE FIX: decide and write in one INSERT ... ON CONFLICT DO UPDATE ... WHERE. Postgres locks the
-- conflicting row and evaluates the WHERE against its latest committed version, so an end that
-- commits first is always seen, and one that commits later queues behind this write and stands.
--
-- THE RULE IS UNCHANGED (stripe-webhook/activation_gate.mjs activationDecision is its reference):
--   no row                                         -> insert active
--   cancelled, cancelled_at AFTER the purchase     -> leave it (a late or redelivered purchase)
--   cancelled with no cancelled_at (legacy row)    -> activate (unchanged; owner decision)
--   pending / active / rejected / suspended        -> activate (unchanged; review F F6 asks the
--                                                     owner whether rejected/suspended should refuse)
-- Which Stripe time counts as "the purchase" is the caller's argument (session.created today;
-- review F F13 proposes event.created) and an owner decision; this function does not choose.
--
-- Callable by the service role only (the webhook). A NULL argument is refused (22004) rather than
-- read as "no end time": the previous JS compared against undefined and fell open.
--
-- Reversible: DROP FUNCTION public.activate_paid_relationship(uuid, uuid, timestamptz);
-- (touches no data) -- but only after redeploying a webhook build that does not call it.

BEGIN;
-- Independent review H, P2-1: 204 is safe only on top of 203 (on 000-202 a coach could backdate
-- cancelled_at and turn a redelivered old purchase into a re-activation). 203 and 204 are separate
-- approvals, so the order is enforced here rather than trusted.
DO $precondition$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger
                  WHERE tgrelid = 'public.coach_client_relationships'::regclass
                    AND tgname = 'trg_relationship_transitions' AND NOT tgisinternal
                    AND tgenabled IN ('O', 'A'))   -- review A, A-3: a DISABLED trigger is not 203
     OR to_regprocedure('public.enforce_relationship_transitions()') IS NULL THEN
    RAISE EXCEPTION 'migration 204 requires migration 203 (trg_relationship_transitions) to be applied first';
  END IF;
END
$precondition$;
CREATE OR REPLACE FUNCTION public.activate_paid_relationship(
  p_client uuid, p_coach uuid, p_purchased_at timestamptz)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_id uuid;
BEGIN
  IF p_client IS NULL OR p_coach IS NULL OR p_purchased_at IS NULL THEN
    RAISE EXCEPTION 'activate_paid_relationship: client, coach and purchase time are required'
      USING ERRCODE = '22004';
  END IF;
  -- Review A, A-1: a relationship has two parties (113's INSERT policy, coach_id <> client_id, which
  -- this definer bypasses). A coach buying its own package must not create one. Answered as 'left:'
  -- so the webhook records the payment for review and answers 200 instead of retrying for three days.
  IF p_client = p_coach THEN
    RETURN 'left: client and coach are the same account';
  END IF;
  INSERT INTO public.coach_client_relationships AS r (client_id, coach_id, status)
  VALUES (p_client, p_coach, 'active')
  ON CONFLICT (client_id, coach_id) DO UPDATE SET status = 'active'
   WHERE NOT (r.status = 'cancelled'
              AND r.cancelled_at IS NOT NULL
              AND r.cancelled_at > p_purchased_at)
  RETURNING r.id INTO v_id;
  RETURN CASE WHEN v_id IS NULL THEN 'left: purchase predates the cancellation' ELSE 'activated' END;
END
$function$;
REVOKE ALL ON FUNCTION public.activate_paid_relationship(uuid, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.activate_paid_relationship(uuid, uuid, timestamptz) TO service_role;
COMMENT ON FUNCTION public.activate_paid_relationship(uuid, uuid, timestamptz) IS
  'Migration 204 (review F F4): the stripe-webhook activation, decided and written in one statement. Service role only.';
COMMIT;
