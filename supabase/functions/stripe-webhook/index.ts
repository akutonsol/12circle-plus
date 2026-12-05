// Stripe webhook → reconciles checkout + subscription lifecycle into Supabase.
// Handles:
//   checkout.session.completed               → grant what the session bought, ONLY once paid
//   checkout.session.async_payment_succeeded → a delayed payment cleared: grant it then
//   checkout.session.async_payment_failed    → nothing granted; the failure is recorded
//     (the three checkout events: checkout_fulfilment.mjs, ledger in migration 208)
//   customer.subscription.updated            → sync status / period / cancel flag
//   customer.subscription.deleted            → mark canceled
// All writes use the service-role client (bypasses RLS). Signature is verified
// against STRIPE_WEBHOOK_SECRET so only Stripe can write here.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import Stripe from 'https://esm.sh/stripe@16.12.0?target=deno';
import { currentSubscription } from './current_subscription.mjs';
import { handleCheckoutEvent, subscriptionFields } from './checkout_fulfilment.mjs';

const STRIPE_SECRET_KEY = Deno.env.get('STRIPE_SECRET_KEY') ?? '';
const WEBHOOK_SECRET = Deno.env.get('STRIPE_WEBHOOK_SECRET') ?? '';
const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? '';
const SUPABASE_SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';

const stripe = new Stripe(STRIPE_SECRET_KEY, {
  apiVersion: '2024-06-20',
  httpClient: Stripe.createFetchHttpClient(),
});
// Deno needs the async crypto provider for signature verification.
const cryptoProvider = Stripe.createSubtleCryptoProvider();

const db = createClient(SUPABASE_URL, SUPABASE_SERVICE_KEY);

// R2-8: the price(s) this deployment SELLS for each platform plan (the same configuration
// create-checkout reads). A known platform subscription with any item on a price that is not its OWN
// plan's (WP1 review W1-4: not merely "some sold price") is flagged for review; access is never
// changed by it. Coach and package subscriptions use per-coach inline prices and are not judged.
const envPrice = (k: string) => Deno.env.get(k) ?? '';
const TIER_PRICE: Record<string, string> = {
  starter: envPrice('STRIPE_COACH_STARTER_PRICE_ID'),
  growth: envPrice('STRIPE_COACH_GROWTH_PRICE_ID'),
  elite: envPrice('STRIPE_COACH_ELITE_PRICE_ID'),
};
function soldPricesFor(kind: string, tier: string | null): Set<string> {
  const pick = (xs: string[]) => new Set(xs.filter(Boolean));
  if (kind === 'self_guided') return pick([envPrice('STRIPE_SELF_GUIDED_PRICE_ID')]);
  if (kind === 'ai_guided') return pick([envPrice('STRIPE_AI_GUIDED_PRICE_ID')]);
  // WP3-A16 / RR4-5: own-key lookup only.
  if (kind === 'coach_plan') return tier && Object.hasOwn(TIER_PRICE, tier) && TIER_PRICE[tier] ? pick([TIER_PRICE[tier]]) : pick(Object.values(TIER_PRICE));
  return new Set();          // coach / package_monthly: per-coach inline prices, not judged
}
const COACH_SCOPED = new Set(['coach', 'package_monthly']);

// `canceled_at` is optional here and set only on the deleted event (Q11). Typed
// explicitly so adding it below is a checked assignment rather than a widening cast.
function subStatusFields(sub: Stripe.Subscription): {
  status: string;
  stripe_price_id: string | null;
  current_period_end: string | null;
  cancel_at_period_end: boolean;
  canceled_at?: string;
} {
  return subscriptionFields(sub);   // one mapping, shared with checkout_fulfilment.mjs
}

// Every database write is checked. supabase-js reports a failed write as
// `{ error }` instead of throwing, so a payment whose access write failed used to
// answer Stripe 200 and was never retried: paid, with no access. Throwing lands
// in the handler's catch, which answers 500, and Stripe redelivers. The writes
// are idempotent (conflict targets on every upsert), so a redelivery is safe.
// deno-lint-ignore no-explicit-any
async function must(write: PromiseLike<{ error: any }>, what: string): Promise<void> {
  const { error } = await write;
  if (error) throw new Error(`${what} failed: ${error.message ?? error}`);
}
// The same check for a write that reports the rows it changed (R2-8 needs to know whether the
// subscription event matched a local row at all).
// deno-lint-ignore no-explicit-any
async function mustRows(write: PromiseLike<{ data: any; error: any }>, what: string): Promise<any[]> {
  const { data, error } = await write;
  if (error) throw new Error(`${what} failed: ${error.message ?? error}`);
  return Array.isArray(data) ? data : [];
}

Deno.serve(async (req: Request) => {
  // R2-F11e (payment review 2): unset, the secret was '' and every delivery was verified against
  // an empty key. Refuse before reading anything; Stripe retries a 500 once it is configured.
  if (!WEBHOOK_SECRET) {
    console.error('stripe-webhook: STRIPE_WEBHOOK_SECRET is not set; refusing every delivery');
    return new Response('Webhook signing secret not configured', { status: 500 });
  }
  const sig = req.headers.get('stripe-signature');
  if (!sig) return new Response('Missing signature', { status: 400 });

  const raw = await req.text();
  let event: Stripe.Event;
  try {
    event = await stripe.webhooks.constructEventAsync(raw, sig, WEBHOOK_SECRET, undefined, cryptoProvider);
  } catch (e) {
    console.error('Signature verification failed:', e);
    return new Response('Bad signature', { status: 400 });   // WP3-A16: detail stays in the log
  }

  try {
    switch (event.type) {
      case 'checkout.session.completed':
      case 'checkout.session.async_payment_succeeded':
      case 'checkout.session.async_payment_failed': {
        // Grants only on a confirmed payment, at most once per session, and records every
        // outcome -- including a paid purchase that could not be fully granted -- server-side.
        // event.id and the session id travel to the ledger (migration 208) with the outcome.
        const result = await handleCheckoutEvent({ db, stripe, event, log: console });
        console.log('stripe-webhook: checkout', event.type, event.id, result.outcome);
        break;
      }

      case 'customer.subscription.created':     // WP1 review W1-3: a subscription made live outside checkout
      case 'customer.subscription.updated':
      case 'customer.subscription.deleted': {
        // The subscription as Stripe holds it now, not as this (possibly late)
        // event saw it -- see current_subscription.mjs.
        const sub = await currentSubscription(
          stripe, event.type, event.data.object as Stripe.Subscription) as Stripe.Subscription;
        const fields = subStatusFields(sub);
        let handledAt: string | null = null;   // the Q11 fallback moment, when Stripe gave none
        if (event.type === 'customer.subscription.deleted') {
          fields.status = 'canceled';
          // OWNER DECISION Q11 · the authorized writer for the cancellation EVENT.
          //
          // Churn is defined as cancellations recorded WITHIN a month over the
          // subscriptions active when it began, so it needs the moment of departure and
          // not merely the resulting state. This handler is the system-of-record path for
          // that moment — it already writes `status = 'canceled'` here — so the timestamp
          // is written in the SAME update rather than inferred later by a trigger, which
          // would record when we noticed instead of when it happened.
          //
          // STRIPE'S OWN `canceled_at` IS PREFERRED, and the fallback is named rather than
          // silent: when Stripe omits it we record the moment this event was handled,
          // which is a real moment of the same event and the closest authoritative value
          // available. Neither is derived from `updated_at` or `current_period_end` — the
          // inference the ruling forbids, since one moves on any write and the other is a
          // billing boundary rather than a departure.
          //
          // PAY-N3 (core follow-ups 2026-12-03): the fallback is written only where no
          // cancellation time is recorded yet (below, after the status write). Stripe
          // redelivers; a redelivery without canceled_at used to re-stamp the departure with
          // the moment of the REDELIVERY, moving it -- possibly into the next churn month.
          if (sub.canceled_at) {
            fields.canceled_at = new Date(sub.canceled_at * 1000).toISOString();
          } else {
            handledAt = new Date().toISOString();
          }
        }
        // K-23 · 'canceled' is terminal in Stripe: a canceled subscription is
        // never live again. An `updated` event that arrives after the
        // `deleted` one (Stripe does not order deliveries) used to overwrite
        // 'canceled' with the stale live status -- restoring access nobody pays
        // for. Only the deletion itself may touch a canceled row.
        let update = db.from('subscriptions')
          .update(fields)
          .eq('stripe_subscription_id', sub.id);
        if (event.type !== 'customer.subscription.deleted') {
          update = update.neq('status', 'canceled');
        }
        const matched = await mustRows(update.select('id, kind, plan_tier'), 'update subscription status');

        // R2-8 (payment review R2; migration 245): an event that matched no live local row used to be
        // acknowledged with nothing recorded -- a LIVE subscription billing a customer with no local
        // record. The review writer decides (it answers 'known' for K-23's canceled row, ignores
        // incomplete ones) and is idempotent per event; a failure is a 500 so Stripe redelivers.
        // Nothing here grants access.
        const review = async (reason: string) => {
          const { error: reviewError } = await db.rpc('record_subscription_review', {
            p_reason: reason,
            p_event_id: event.id,
            p_event_type: event.type,
            p_event_created: new Date((event.created ?? Math.floor(Date.now() / 1000)) * 1000).toISOString(),
            p_subscription_id: sub.id,
            p_status: fields.status,
            p_customer_id: typeof sub.customer === 'string' ? sub.customer : (sub.customer as { id?: string } | null)?.id ?? null,
            p_price_id: fields.stripe_price_id,
            p_metadata: sub.metadata ?? {},
          });
          if (reviewError) throw new Error(`record subscription review failed: ${reviewError.message ?? reviewError}`);
        };
        if (matched.length === 0) {
          await review('unknown_subscription');
        } else if (event.type !== 'customer.subscription.deleted') {
          const itemPrices: string[] = (sub.items?.data ?? [])
            .map((i: { price?: { id?: string } }) => i.price?.id ?? '').filter(Boolean);
          for (const m of matched as { kind?: string; plan_tier?: string | null }[]) {
            const sold = soldPricesFor(m.kind ?? '', m.plan_tier ?? null);
            const odd = itemPrices.find((p) => !sold.has(p));
            if (sold.size > 0 && odd) {
              fields.stripe_price_id = odd;      // the price that needs a human, for the review row
              await review('unexpected_price');
              break;
            }
          }
          // WP1 review W1-1 (R2-9): a period-end cancellation Stripe reports -- the update
          // cancel-subscription just made, or one made in the Billing Portal -- tells the coach through
          // the same once-per-period function cancel-subscription calls, whichever runs first.
          if (fields.cancel_at_period_end === true) {
            for (const m of matched as { id: string; kind?: string }[]) {
              if (!COACH_SCOPED.has(m.kind ?? '')) continue;
              const { error: schedError } = await db.rpc('schedule_coaching_end', {
                p_subscription: m.id, p_ends_at: fields.current_period_end,
              });
              if (schedError) throw new Error(`record coaching end notice failed: ${schedError.message ?? schedError}`);
            }
          }
        }
        if (handledAt) {
          // First value wins: a row that already carries a cancellation time keeps it.
          await must(db.from('subscriptions')
            .update({ canceled_at: handledAt })
            .eq('stripe_subscription_id', sub.id)
            .is('canceled_at', null), 'stamp cancellation time');
        }

        // OWNER DECISION 2, 2026-11-15: a coaching subscription that ends --
        // the period-end cancellation the client asked for, a Billing Portal
        // cancel, or retries exhausted -- ends the coaching it paid for. Until
        // this event the relationship stays active ("coaching lasts until then").
        if (event.type === 'customer.subscription.deleted') {
          const { data: row, error: rowError } = await db.from('subscriptions')
            .select('id')
            .eq('stripe_subscription_id', sub.id)
            .maybeSingle();
          if (rowError) throw new Error(`read ended subscription failed: ${rowError.message}`);
          if (row?.id) {
            // R2-9 (payment review R2; migration 245): the end of the ACTIVE coaching this
            // subscription paid for and the coach's "Coaching has ended" notice are ONE transaction
            // (end_coaching_for_subscription). It used to be two writes, and a failed notice after a
            // committed end was lost: the redelivery changed no row and never told the coach. A
            // redelivered `deleted` event, or one for a relationship the client had already ended,
            // ends and announces nothing. A failure is a 500 so Stripe redelivers.
            const { error: endError } = await db.rpc('end_coaching_for_subscription', {
              p_subscription: row.id, p_by: 'billing',
            });
            if (endError) throw new Error(`end coaching relationship failed: ${endError.message ?? endError}`);
          }
        }
        break;
      }
    }
    return new Response(JSON.stringify({ received: true }), {
      status: 200,
      headers: { 'Content-Type': 'application/json' },
    });
  } catch (e) {
    console.error('Webhook handler error:', e);
    return new Response('Handler error', { status: 500 });   // WP3-A16: detail stays in the log
  }
});
