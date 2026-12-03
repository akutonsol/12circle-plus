-- Migration 208. One server-side record per Stripe Checkout session: whether it is awaiting a
-- delayed payment, fulfilled, or failed, and -- when money was taken but an entitlement could not
-- be granted -- why. (Core payment-integrity pass 2026-12-03: W2-PAY, review F/H P2-3, K-01.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["208"]. Independent of 193-204 except that the stripe-webhook build that
-- reads and writes this table (checkout_fulfilment.mjs) also calls 204's activate_paid_relationship.
-- Apply BEFORE deploying that build: it has no fallback, so on a database without this table every
-- checkout event answers 500 (fail closed: nothing is granted) and Stripe retries until it exists.
-- The create-checkout build of the same pass also reads it (a purchase still clearing blocks a second
-- one): deployed first, every subscription/membership/coach-plan checkout would answer 503.
--
-- THE DEFECTS THIS IS THE SERVER HALF OF (supabase/tests/functions/checkout_fulfilment.test.mjs
-- for the webhook half; supabase/tests/local/checkout_ledger_208_replay.sh for this file)
--   W2-PAY  checkout.session.completed granted access, marked the payment paid and granted session
--           credits whatever the session's payment_status -- including 'unpaid' (ACH, SEPA and other
--           delayed methods, when the Stripe account offers them). The webhook now grants only on a
--           confirmed payment and records the waiting session HERE ('awaiting_payment'), then grants
--           on checkout.session.async_payment_succeeded or records 'payment_failed'.
--   P2-3    a paid purchase that 204 refuses to activate ('left: ...') was a console.warn and a 200:
--           money taken, no relationship, and no durable trace. It is now recorded here with the
--           Stripe ids, the parties and the amount, and `needs_review` is true. WHAT TO DO about it
--           (refund, re-link, cancel the Stripe subscription) is an owner/ops decision this table
--           does not make.
--   replay  a redelivered or replayed event for a session already fulfilled re-ran every grant
--           (re-registering a cancelled event registration, re-setting a coach's capacity to the
--           tier bought months ago). The webhook now reads this row first and answers a fulfilled
--           or failed session with no writes.
--
-- WHY A STATE MACHINE IN SQL: Stripe does not order deliveries. completed('unpaid') may arrive
-- after async_payment_succeeded; two deliveries of one event may run at once. The only write path
-- is record_checkout_outcome(), whose single INSERT ... ON CONFLICT DO UPDATE ... WHERE moves a row
-- only awaiting_payment -> fulfilled | payment_failed. A terminal state is never overwritten, so a
-- late 'unpaid' completion cannot demote a fulfilled session, and of two concurrent writers the
-- second waits on the row lock and sees the first. A terminal event that CONTRADICTS the recorded
-- terminal state (should never happen; Stripe sessions are final) leaves the state as it is and is
-- appended to `exception`, so the row surfaces as needs_review.
--
-- WHO MAY SEE IT: nobody but the server. RLS on with no policy; anon and authenticated hold no
-- privilege; service_role may SELECT (the webhook's replay check, ops queries) but cannot write
-- the table directly -- only through the function, so the state machine cannot be bypassed.
--
-- Reversible: DROP FUNCTION public.record_checkout_outcome(text, text, text, text, text, uuid, uuid,
-- uuid, bigint, text, text, text, text); DROP TABLE public.stripe_checkout_ledger; -- but only after
-- redeploying a webhook build that does not use them, and after exporting any needs_review rows.

BEGIN;

CREATE TABLE IF NOT EXISTS public.stripe_checkout_ledger (
  checkout_session_id  text PRIMARY KEY CHECK (checkout_session_id <> ''),
  state                text NOT NULL CHECK (state IN ('awaiting_payment', 'fulfilled', 'payment_failed')),
  kind                 text,
  -- SET NULL, not CASCADE: a record of money taken outlives the account; the Stripe session id
  -- still identifies the purchase. (Whether it should is a retention question for the owner.)
  user_id              uuid REFERENCES public.user_profiles(id) ON DELETE SET NULL,   -- the purchaser (metadata.user_id)
  coach_id             uuid REFERENCES public.user_profiles(id) ON DELETE SET NULL,
  payment_id           uuid REFERENCES public.payments(id) ON DELETE SET NULL,
  amount_total         bigint,          -- Stripe session.amount_total, minor units
  currency             text,
  payment_status       text,            -- Stripe session.payment_status as last seen
  relationship_outcome text,            -- 'activated' | 'left: ...' | NULL (no coaching relationship)
  exception            text,            -- why a paid purchase did not get everything it paid for
  needs_review         boolean GENERATED ALWAYS AS (exception IS NOT NULL) STORED,
  first_event_id       text NOT NULL,
  first_event_type     text NOT NULL,
  last_event_id        text NOT NULL,
  last_event_type      text NOT NULL,
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS stripe_checkout_ledger_needs_review
  ON public.stripe_checkout_ledger (created_at) WHERE needs_review;

ALTER TABLE public.stripe_checkout_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_checkout_ledger FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.stripe_checkout_ledger TO service_role;

COMMENT ON TABLE public.stripe_checkout_ledger IS
  'Migration 208: one row per Stripe Checkout session (awaiting_payment -> fulfilled | payment_failed). '
  'needs_review = money taken but an entitlement not granted. Server only; written by record_checkout_outcome().';

CREATE OR REPLACE FUNCTION public.record_checkout_outcome(
  p_session              text,
  p_state                text,
  p_event_id             text,
  p_event_type           text,
  p_kind                 text,
  p_user                 uuid,
  p_coach                uuid,
  p_payment              uuid,
  p_amount_total         bigint,
  p_currency             text,
  p_payment_status       text,
  p_relationship_outcome text,
  p_exception            text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_state text;
  v_user  uuid := p_user;
  v_coach uuid := p_coach;
  v_pay   uuid := p_payment;
  v_exc   text := p_exception;
BEGIN
  IF p_session IS NULL OR p_session = '' OR p_event_id IS NULL OR p_event_id = ''
     OR p_event_type IS NULL OR p_event_type = '' THEN
    RAISE EXCEPTION 'record_checkout_outcome: session, event id and event type are required'
      USING ERRCODE = '22004';
  END IF;
  IF p_state IS NULL OR p_state NOT IN ('awaiting_payment', 'fulfilled', 'payment_failed') THEN
    RAISE EXCEPTION 'record_checkout_outcome: unknown state %', p_state USING ERRCODE = '22023';
  END IF;

  -- Integration review 5, F5: the record of money taken must be writable even when a party's
  -- profile (or the payment row) is gone -- otherwise the FK refuses it, the webhook answers 500 on
  -- every Stripe retry, the grants re-run each time and no needs_review row ever appears. An unknown
  -- id is stored as NULL and named in `exception`, which flags the row for review.
  IF v_user IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_profiles WHERE id = v_user) THEN
    v_exc := concat_ws('; ', v_exc, 'purchaser ' || v_user || ' has no profile'); v_user := NULL;
  END IF;
  IF v_coach IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_profiles WHERE id = v_coach) THEN
    v_exc := concat_ws('; ', v_exc, 'coach ' || v_coach || ' has no profile'); v_coach := NULL;
  END IF;
  IF v_pay IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.payments WHERE id = v_pay) THEN
    v_exc := concat_ws('; ', v_exc, 'payment ' || v_pay || ' not found'); v_pay := NULL;
  END IF;

  INSERT INTO public.stripe_checkout_ledger AS l (
    checkout_session_id, state, kind, user_id, coach_id, payment_id, amount_total, currency,
    payment_status, relationship_outcome, exception,
    first_event_id, first_event_type, last_event_id, last_event_type)
  VALUES (
    p_session, p_state, p_kind, v_user, v_coach, v_pay, p_amount_total, p_currency,
    p_payment_status, p_relationship_outcome, v_exc,
    p_event_id, p_event_type, p_event_id, p_event_type)
  ON CONFLICT (checkout_session_id) DO UPDATE SET
    -- awaiting_payment -> terminal: the terminal event's facts replace the waiting ones.
    -- terminal -> a DIFFERENT terminal (Stripe says a session is final, so this should never
    -- happen): the state is NOT changed, the contradiction is appended to `exception` and the row
    -- becomes needs_review -- a payment failure after access was granted, or a success after it
    -- was refused, is exactly what ops must see. Every other repeat changes nothing.
    state                = CASE WHEN l.state = 'awaiting_payment' THEN EXCLUDED.state ELSE l.state END,
    kind                 = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.kind, l.kind) ELSE l.kind END,
    user_id              = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.user_id, l.user_id) ELSE l.user_id END,
    coach_id             = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.coach_id, l.coach_id) ELSE l.coach_id END,
    payment_id           = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.payment_id, l.payment_id) ELSE l.payment_id END,
    amount_total         = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.amount_total, l.amount_total) ELSE l.amount_total END,
    currency             = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.currency, l.currency) ELSE l.currency END,
    payment_status       = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.payment_status, l.payment_status) ELSE l.payment_status END,
    relationship_outcome = CASE WHEN l.state = 'awaiting_payment' THEN EXCLUDED.relationship_outcome ELSE l.relationship_outcome END,
    -- An exception recorded while waiting (an unrecognised payment_status) is kept unless the
    -- terminal outcome carries its own.
    exception            = CASE WHEN l.state = 'awaiting_payment' THEN COALESCE(EXCLUDED.exception, l.exception)
                                ELSE concat_ws('; ', l.exception,
                                       'contradicting ' || EXCLUDED.state || ' from ' || EXCLUDED.last_event_type
                                       || ' ' || EXCLUDED.last_event_id || ' after ' || l.state) END,
    last_event_id        = EXCLUDED.last_event_id,
    last_event_type      = EXCLUDED.last_event_type,
    updated_at           = now()
   WHERE (l.state = 'awaiting_payment' AND EXCLUDED.state <> 'awaiting_payment')
      OR (l.state <> 'awaiting_payment' AND EXCLUDED.state <> 'awaiting_payment'
          AND EXCLUDED.state <> l.state
          -- the same contradicting event redelivered is recorded once
          AND strpos(COALESCE(l.exception, ''), ' ' || EXCLUDED.last_event_id || ' after ') = 0)
  RETURNING l.state INTO v_state;

  IF v_state IS NULL THEN
    -- Nothing written: a repeat of a terminal outcome, a repeated 'awaiting_payment', or a
    -- contradiction already recorded.
    SELECT l.state INTO v_state FROM public.stripe_checkout_ledger l WHERE l.checkout_session_id = p_session;
    RETURN 'unchanged: ' || v_state;
  END IF;
  IF v_state <> p_state THEN
    RETURN 'contradicted: ' || v_state;   -- recorded as needs_review; the state stands
  END IF;
  RETURN v_state;                         -- written (new row, or awaiting -> terminal)
END
$function$;

REVOKE ALL ON FUNCTION public.record_checkout_outcome(text, text, text, text, text, uuid, uuid, uuid, bigint, text, text, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_checkout_outcome(text, text, text, text, text, uuid, uuid, uuid, bigint, text, text, text, text)
  TO service_role;
COMMENT ON FUNCTION public.record_checkout_outcome(text, text, text, text, text, uuid, uuid, uuid, bigint, text, text, text, text) IS
  'Migration 208: the only writer of stripe_checkout_ledger. awaiting_payment -> fulfilled | payment_failed; a terminal state never changes (a contradicting terminal event is appended to exception, making the row needs_review). Service role only.';

COMMIT;
