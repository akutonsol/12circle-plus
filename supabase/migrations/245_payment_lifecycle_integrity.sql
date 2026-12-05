-- Migration 245. Payment lifecycle integrity: unknown and unexpected Stripe subscriptions are flagged
-- for review (R2-8), and the cancellation notices are sent exactly once with the state change they
-- describe (R2-9). (Phase 6 work package 1; payment review R2, findings R2-8 and R2-9.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["245"]. Depends on 001 (subscriptions, coach_client_relationships,
-- notifications), 153 (admin_can), 203 (relationship transitions; the service path may end a
-- relationship), 209 (notifications authorization: these functions write as the server), 243
-- (cancelled_by values 'client' / 'billing' are in the CHECK set). Additive: one table, one trigger,
-- three SECURITY DEFINER functions executable by service_role only, one new column. ONE BACKFILL (re-review
-- W2-1, below): existing subscriptions rows that already carry a period-end cancellation get
-- coaching_end_noticed_for set, so a redelivery does not re-send a notice sent before 245 (WP5 found the
-- earlier "no existing row is rewritten" line wrong; comment-only correction).
--
-- R2-8 THE DEFECT (supabase/functions/stripe-webhook/index.ts, customer.subscription.updated /
--   .deleted). The handler updates `subscriptions WHERE stripe_subscription_id = <id>`. When no local
--   row has that id -- a subscription-mode checkout whose delayed payment failed (no local row is
--   written) and whose later invoice succeeded, a subscription created in the Stripe dashboard, a
--   row lost to an error -- the update matches nothing, Stripe gets 200, and a LIVE subscription that
--   bills a customer exists with no local record and nothing flagged. A known platform subscription
--   moved to a price this app does not sell (Billing Portal, dashboard) is likewise never noticed.
--
-- R2-8 THE MECHANISM (no access is ever granted from here; the queue is evidence for a human):
--   * stripe_subscription_reviews: one row per (Stripe subscription, reason). Server-only writes; an
--     admin holding Monetization/view may read it.
--   * record_subscription_review(...): the webhook's single writer.
--       reason 'unknown_subscription': recorded only when NO local subscriptions row carries the id
--         ('known' otherwise -- e.g. K-23's canceled row), and only for a LIVE Stripe status
--         (active, trialing, past_due, unpaid, paused) unless a review row already exists (then its
--         status is kept current, e.g. moved to canceled). Incomplete subscriptions are the normal
--         first state of every checkout and are not recorded.
--       reason 'unexpected_price': the webhook passes it for a known PLATFORM subscription whose
--         price is not one this deployment sells; recorded only when a local row exists.
--     Idempotent per Stripe event id (a redelivery changes nothing), and ordered by the event's
--     creation time (an older event arriving late never overwrites a newer status or price).
--   * trg_subscription_review_matched: when a local subscriptions row later gets that Stripe id (a
--     checkout completion delivered after the subscription events), the open unknown_subscription
--     review is marked 'matched' with the time -- reconciliation, not deletion.
--
-- R2-9 THE DEFECT (supabase/functions/cancel-subscription/index.ts). Every call on the scheduled
--   (period-end) path inserted "A client is ending coaching" again; every retry of the immediate path
--   inserted "A client ended coaching" again even when the relationship was already ended; neither
--   insert's {error} was read on the scheduled path. The webhook's `deleted` handler notified only
--   when its own update ended the relationship -- correct -- but in a SEPARATE write: a failed insert
--   after a committed end left the coach never told, because the redelivery changed no row.
--
-- R2-9 THE MECHANISM: the state change and its notice are ONE transaction.
--   * schedule_coaching_end(subscription row, ends_at): sets cancel_at_period_end (if not set) and,
--     for a COACH-scoped row whose "coaching_ending" notice has not been sent for that period
--     (subscriptions.coaching_end_noticed_for), writes the notice in the same transaction. Keyed on
--     the notice, not on the flag, because the webhook also sets the flag (WP1 review W1-1); the
--     webhook calls this function too (covers Billing Portal cancels). Withdrawing the cancellation
--     clears the key (trg_subscription_coaching_end_reset), so a later cancellation is told again.
--   * end_coaching_for_subscription(subscription row, by): ends the relationship the subscription
--     paid for ('billing': an ACTIVE one; 'client': an active or pending one -- not a rejected or
--     suspended row, W1-9) and, only when this call ended it, writes "coaching_ended" in the same
--     transaction. Nothing ends while another LIVE coaching subscription for the same client and
--     coach still pays (W1-6). A relationship already ended (e.g. from the app) is not re-notified.
--   Notice texts are the ones the functions wrote before (unchanged copy; display names in
--   coach-bound text remain the open owner item from 209's report).
--
-- NOT DECIDED HERE (owner): what a reviewer does with a queued subscription (cancel / refund /
--   attach to an account), who may dismiss it, how long rows are kept. See the register (Phase 6).
--
-- ROLLBACK: DROP TRIGGER trg_subscription_review_matched ON public.subscriptions;
--   DROP TRIGGER trg_subscription_coaching_end_reset ON public.subscriptions; ALTER TABLE
--   public.subscriptions DROP COLUMN coaching_end_noticed_for; DROP FUNCTION
--   public.subscription_coaching_end_reset(), public.subscription_review_matched(), public.record_subscription_review(text, text,
--   text, timestamptz, text, text, text, text, jsonb), public.schedule_coaching_end(uuid, timestamptz),
--   public.end_coaching_for_subscription(uuid, text); DROP TABLE public.stripe_subscription_reviews;
--   and redeploy the previous cancel-subscription / stripe-webhook (they call these functions).

BEGIN;

-- ── R2-8 · the review queue ───────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.stripe_subscription_reviews (
  stripe_subscription_id text        NOT NULL,
  reason                 text        NOT NULL
                         CONSTRAINT stripe_subscription_reviews_reason_check
                         CHECK (reason IN ('unknown_subscription', 'unexpected_price')),
  state                  text        NOT NULL DEFAULT 'open'
                         CONSTRAINT stripe_subscription_reviews_state_check
                         CHECK (state IN ('open', 'matched')),
  stripe_status          text,
  stripe_customer_id     text,
  stripe_price_id        text,
  metadata               jsonb       NOT NULL DEFAULT '{}'::jsonb,
  first_event_id         text        NOT NULL,
  last_event_id          text        NOT NULL,
  last_event_type        text        NOT NULL,
  last_event_created     timestamptz NOT NULL,
  first_seen_at          timestamptz NOT NULL DEFAULT now(),
  last_seen_at           timestamptz NOT NULL DEFAULT now(),
  resolved_at            timestamptz,
  PRIMARY KEY (stripe_subscription_id, reason)
);
ALTER TABLE public.stripe_subscription_reviews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.stripe_subscription_reviews FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.stripe_subscription_reviews TO authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.stripe_subscription_reviews TO service_role;
DROP POLICY IF EXISTS "monetization admins read subscription reviews" ON public.stripe_subscription_reviews;
CREATE POLICY "monetization admins read subscription reviews" ON public.stripe_subscription_reviews
  FOR SELECT TO authenticated USING (public.admin_can('Monetization', 'view'));
COMMENT ON TABLE public.stripe_subscription_reviews IS
  '245 (R2-8) · Stripe subscriptions that need a human: live ones with no local row '
  '(unknown_subscription) and known platform ones on a price this app does not sell '
  '(unexpected_price). Evidence only: nothing here grants access. Written only by '
  'record_subscription_review (service_role); read by Monetization/view admins.';

CREATE OR REPLACE FUNCTION public.record_subscription_review(
  p_reason text, p_event_id text, p_event_type text, p_event_created timestamptz,
  p_subscription_id text, p_status text, p_customer_id text, p_price_id text,
  p_metadata jsonb DEFAULT '{}'::jsonb
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_known  boolean;
  v_row    public.stripe_subscription_reviews%ROWTYPE;
  v_live   boolean := p_status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused');
BEGIN
  IF p_reason IS NULL OR p_reason NOT IN ('unknown_subscription', 'unexpected_price') THEN
    RAISE EXCEPTION 'record_subscription_review: unknown reason %', p_reason USING ERRCODE = '22023';
  END IF;
  IF coalesce(btrim(p_subscription_id), '') = '' OR coalesce(btrim(p_event_id), '') = ''
     OR p_event_created IS NULL OR coalesce(btrim(p_event_type), '') = '' THEN
    RAISE EXCEPTION 'record_subscription_review: subscription id, event id, type and time are required'
      USING ERRCODE = '22023';
  END IF;

  -- One writer per subscription at a time (concurrent deliveries of different events).
  PERFORM pg_advisory_xact_lock(hashtextextended('stripe_subscription_review:' || p_subscription_id, 0));

  v_known := EXISTS (SELECT 1 FROM public.subscriptions s WHERE s.stripe_subscription_id = p_subscription_id);
  IF p_reason = 'unknown_subscription' AND v_known THEN
    RETURN 'known';
  END IF;
  IF p_reason = 'unexpected_price' AND NOT v_known THEN
    RETURN 'unknown';                 -- the webhook records unknown_subscription for these instead
  END IF;

  SELECT * INTO v_row FROM public.stripe_subscription_reviews
   WHERE stripe_subscription_id = p_subscription_id AND reason = p_reason
   FOR UPDATE;

  IF NOT FOUND THEN
    IF p_reason = 'unknown_subscription' AND NOT v_live THEN
      RETURN 'ignored_not_live';      -- incomplete / canceled with nothing to review
    END IF;
    INSERT INTO public.stripe_subscription_reviews
      (stripe_subscription_id, reason, stripe_status, stripe_customer_id, stripe_price_id, metadata,
       first_event_id, last_event_id, last_event_type, last_event_created)
    VALUES
      (p_subscription_id, p_reason, p_status, p_customer_id, p_price_id, coalesce(p_metadata, '{}'::jsonb),
       p_event_id, p_event_id, p_event_type, p_event_created);
    RETURN 'recorded';
  END IF;

  IF v_row.last_event_id = p_event_id THEN
    RETURN 'already_recorded';        -- a redelivery of the same event
  END IF;
  IF p_event_created < v_row.last_event_created THEN
    UPDATE public.stripe_subscription_reviews SET last_seen_at = now()
     WHERE stripe_subscription_id = p_subscription_id AND reason = p_reason;
    RETURN 'stale_event';             -- older than what is recorded: status/price are not rolled back
  END IF;

  UPDATE public.stripe_subscription_reviews
     SET stripe_status      = p_status,
         stripe_customer_id = coalesce(p_customer_id, stripe_customer_id),
         stripe_price_id    = coalesce(p_price_id, stripe_price_id),
         metadata           = coalesce(p_metadata, metadata),
         last_event_id      = p_event_id,
         last_event_type    = p_event_type,
         last_event_created = p_event_created,
         last_seen_at       = now(),
         -- re-opened: a new unexpected price, or (WP1 review W1-8) a once-matched subscription that has
         -- no local row any more while Stripe still bills it
         state              = CASE WHEN (p_reason = 'unexpected_price'
                                         AND p_price_id IS DISTINCT FROM v_row.stripe_price_id)
                                     OR (p_reason = 'unknown_subscription' AND v_live)
                                   THEN 'open' ELSE state END,
         resolved_at        = CASE WHEN (p_reason = 'unexpected_price'
                                         AND p_price_id IS DISTINCT FROM v_row.stripe_price_id)
                                     OR (p_reason = 'unknown_subscription' AND v_live)
                                   THEN NULL ELSE resolved_at END
   WHERE stripe_subscription_id = p_subscription_id AND reason = p_reason;
  RETURN 'updated';
END;
$$;
REVOKE ALL ON FUNCTION public.record_subscription_review(text, text, text, timestamptz, text, text, text, text, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_subscription_review(text, text, text, timestamptz, text, text, text, text, jsonb)
  TO service_role;

-- Reconciliation: a local row that now carries the Stripe id closes the open unknown_subscription review.
CREATE OR REPLACE FUNCTION public.subscription_review_matched()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.stripe_subscription_id IS NOT NULL THEN
    -- WP1 review W1-7: the same per-subscription lock as record_subscription_review, so a review
    -- written concurrently with this row is either seen here or sees the row (no orphan 'open').
    PERFORM pg_advisory_xact_lock(hashtextextended('stripe_subscription_review:' || NEW.stripe_subscription_id, 0));
    UPDATE public.stripe_subscription_reviews
       SET state = 'matched', resolved_at = now()
     WHERE stripe_subscription_id = NEW.stripe_subscription_id
       AND reason = 'unknown_subscription'
       AND state = 'open';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.subscription_review_matched() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_subscription_review_matched ON public.subscriptions;
CREATE TRIGGER trg_subscription_review_matched
  AFTER INSERT OR UPDATE OF stripe_subscription_id ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.subscription_review_matched();

-- ── R2-9 · a state change and its notice in one transaction ────────────────────────────────
-- WP1 review W1-1: the once-only rule is keyed on the NOTICE (which period it announced), not on
-- cancel_at_period_end -- the webhook's customer.subscription.updated also sets that flag (it is
-- triggered by cancel-subscription's own Stripe call, and by a Billing Portal cancel), so "this call
-- set the flag" is not "the coach has not been told". The webhook calls this function too.
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS coaching_end_noticed_for timestamptz;
-- Re-review W2-1: before this migration every in-app period-end cancellation of coaching already told
-- the coach, so those rows are marked as told -- otherwise the first later Stripe update for them
-- (a card change, a Portal visit) would announce the same cancellation again. A Billing Portal
-- cancellation from before this migration was never announced and stays so (as before; register).
UPDATE public.subscriptions
   SET coaching_end_noticed_for = coalesce(current_period_end, 'infinity'::timestamptz)
 WHERE cancel_at_period_end IS TRUE
   AND kind IN ('coach', 'package_monthly')
   AND status IS DISTINCT FROM 'canceled'
   AND coaching_end_noticed_for IS NULL;
COMMENT ON COLUMN public.subscriptions.coaching_end_noticed_for IS
  '245 (R2-9) · the period end whose "coaching ending" notice was sent (server-written; cleared when '
  'the period-end cancellation is withdrawn, so a later cancellation is told again).';

CREATE OR REPLACE FUNCTION public.subscription_coaching_end_reset()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.cancel_at_period_end IS NOT TRUE AND OLD.cancel_at_period_end IS TRUE THEN
    NEW.coaching_end_noticed_for := NULL;      -- withdrawn: the next cancellation is a new one
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.subscription_coaching_end_reset() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_subscription_coaching_end_reset ON public.subscriptions;
CREATE TRIGGER trg_subscription_coaching_end_reset
  BEFORE UPDATE OF cancel_at_period_end ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.subscription_coaching_end_reset();

CREATE OR REPLACE FUNCTION public.schedule_coaching_end(p_subscription uuid, p_ends_at timestamptz)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_sub     public.subscriptions%ROWTYPE;
  v_changed boolean;
  v_key     timestamptz;
  v_name    text;
  v_when    text;
BEGIN
  IF p_subscription IS NULL THEN
    RAISE EXCEPTION 'schedule_coaching_end: a subscription is required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_sub FROM public.subscriptions WHERE id = p_subscription FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('changed', false, 'notified', false);
  END IF;
  v_changed := v_sub.cancel_at_period_end IS NOT TRUE;
  IF v_changed THEN
    UPDATE public.subscriptions SET cancel_at_period_end = true WHERE id = p_subscription;
    v_sub.coaching_end_noticed_for := NULL;            -- the reset trigger's effect, already known
  END IF;
  IF v_sub.kind NOT IN ('coach', 'package_monthly') OR v_sub.coach_id IS NULL THEN
    RETURN jsonb_build_object('changed', v_changed, 'notified', false);
  END IF;
  v_key := coalesce(p_ends_at, v_sub.current_period_end, 'infinity'::timestamptz);
  IF v_sub.coaching_end_noticed_for IS NOT DISTINCT FROM v_key THEN
    RETURN jsonb_build_object('changed', v_changed, 'notified', false);   -- this period already told
  END IF;
  UPDATE public.subscriptions SET coaching_end_noticed_for = v_key WHERE id = p_subscription;
  SELECT nullif(btrim(concat_ws(' ', first_name, last_name)), '') INTO v_name
    FROM public.user_profiles WHERE id = v_sub.user_id;
  v_when := CASE WHEN v_key = 'infinity'::timestamptz THEN 'the end of their paid period'
                 ELSE to_char(v_key AT TIME ZONE 'UTC', 'Dy Mon DD YYYY') END;
  INSERT INTO public.notifications (recipient_id, type, title, body, data, read)
  VALUES (v_sub.coach_id, 'coaching_ending', 'A client is ending coaching',
          coalesce(v_name, 'A client') || ' has cancelled. Coaching continues until ' || v_when
            || ', the end of the period they paid for.',
          jsonb_build_object('client_id', v_sub.user_id, 'subscription_id', p_subscription), false);
  RETURN jsonb_build_object('changed', v_changed, 'notified', true);
END;
$$;
REVOKE ALL ON FUNCTION public.schedule_coaching_end(uuid, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.schedule_coaching_end(uuid, timestamptz) TO service_role;

CREATE OR REPLACE FUNCTION public.end_coaching_for_subscription(p_subscription uuid, p_by text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_sub   record;
  v_ended int;
  v_name  text;
BEGIN
  IF p_by IS NULL OR p_by NOT IN ('billing', 'client') THEN
    RAISE EXCEPTION 'end_coaching_for_subscription: by must be billing or client (got %)', p_by
      USING ERRCODE = '22023';
  END IF;
  SELECT user_id, coach_id, kind INTO v_sub FROM public.subscriptions WHERE id = p_subscription;
  IF NOT FOUND OR v_sub.kind NOT IN ('coach', 'package_monthly')
     OR v_sub.coach_id IS NULL OR v_sub.user_id IS NULL THEN
    RETURN jsonb_build_object('ended', 0, 'notified', false);
  END IF;
  -- WP1 review W1-6: another LIVE coaching subscription for the same client and coach still pays for
  -- the coaching (a re-purchase while an old deletion was being redelivered, or a package plus a
  -- coach subscription): this one ending ends nothing and announces nothing.
  -- Re-review W2-3: only a subscription that is really collecting counts -- not 'unpaid' (Stripe has
  -- given up), not a row with no Stripe id, not one whose period is already over (a lost deletion).
  IF EXISTS (SELECT 1 FROM public.subscriptions o
              WHERE o.user_id = v_sub.user_id AND o.coach_id = v_sub.coach_id AND o.id <> p_subscription
                AND o.kind IN ('coach', 'package_monthly')
                AND o.status IN ('active', 'trialing', 'past_due')
                AND o.stripe_subscription_id IS NOT NULL
                AND (o.current_period_end IS NULL OR o.current_period_end > now())) THEN
    RETURN jsonb_build_object('ended', 0, 'notified', false, 'still_paid_by_another', true);
  END IF;

  IF p_by = 'billing' THEN
    -- the webhook's rule: the subscription ending ends the ACTIVE coaching it paid for
    UPDATE public.coach_client_relationships
       SET status = 'cancelled', cancelled_by = 'billing',
           cancel_reason = 'subscription_ended', cancelled_at = now()
     WHERE client_id = v_sub.user_id AND coach_id = v_sub.coach_id AND status = 'active';
  ELSE
    -- cancel-subscription's rule: the client's own end of a LIVE request or coaching; an ended,
    -- rejected or platform-suspended row is left alone (WP1 review W1-9: it used to be relabelled
    -- cancelled-by-client and announced); no reason is supplied (OD-28). Whether a client's own
    -- cancellation should end a SUSPENDED relationship is an owner decision (register).
    UPDATE public.coach_client_relationships
       SET status = 'cancelled', cancelled_by = 'client'
     WHERE client_id = v_sub.user_id AND coach_id = v_sub.coach_id AND status IN ('active', 'pending');
  END IF;
  GET DIAGNOSTICS v_ended = ROW_COUNT;
  IF v_ended = 0 THEN
    RETURN jsonb_build_object('ended', 0, 'notified', false);
  END IF;

  IF p_by = 'billing' THEN
    INSERT INTO public.notifications (recipient_id, type, title, body, data, read)
    VALUES (v_sub.coach_id, 'coaching_ended', 'Coaching has ended',
            'A client''s coaching subscription has ended, and so has the coaching relationship.',
            jsonb_build_object('client_id', v_sub.user_id), false);
  ELSE
    SELECT nullif(btrim(concat_ws(' ', first_name, last_name)), '') INTO v_name
      FROM public.user_profiles WHERE id = v_sub.user_id;
    INSERT INTO public.notifications (recipient_id, type, title, body, data, read)
    VALUES (v_sub.coach_id, 'coaching_ended', 'A client ended coaching',
            coalesce(v_name, 'A client') || ' has cancelled their coaching subscription.',
            jsonb_build_object('client_id', v_sub.user_id), false);
  END IF;
  RETURN jsonb_build_object('ended', v_ended, 'notified', true);
END;
$$;
REVOKE ALL ON FUNCTION public.end_coaching_for_subscription(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.end_coaching_for_subscription(uuid, text) TO service_role;

COMMIT;
