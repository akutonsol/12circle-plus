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
    return new Response(`Bad signature: ${e}`, { status: 400 });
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
        if (event.type === 'customer.subscription.updated') {
          update = update.neq('status', 'canceled');
        }
        await must(update, 'update subscription status');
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
            .select('user_id, kind, coach_id')
            .eq('stripe_subscription_id', sub.id)
            .maybeSingle();
          if (rowError) throw new Error(`read ended subscription failed: ${rowError.message}`);
          const coachScoped = row?.kind === 'coach' || row?.kind === 'package_monthly';
          if (coachScoped && row?.coach_id && row?.user_id) {
            const { data: ended, error: endError } = await db.from('coach_client_relationships')
              .update({
                status: 'cancelled',
                cancelled_by: 'billing',
                cancel_reason: 'subscription_ended',
                cancelled_at: new Date().toISOString(),
              })
              .eq('client_id', row.user_id)
              .eq('coach_id', row.coach_id)
              .eq('status', 'active')
              .select('id');
            if (endError) throw new Error(`end coaching relationship failed: ${endError.message ?? endError}`);
            // Notify only when THIS delivery ended it (payment integrity 2026-12-03): a redelivered
            // `deleted` event, or one for a relationship the client had already ended, changes no
            // row and used to tell the coach "coaching has ended" again.
            if ((ended?.length ?? 0) > 0) {
              // PAY-N5: supabase-js answers a failed insert with {error}; it does not throw, so
              // the catch below never saw a refused notice. It is logged, not thrown: the end of
              // the relationship is already committed, a redelivery changes no row and would not
              // notify again, so a 500 would only make Stripe retry for nothing.
              try {
                const { error: notifyError } = await db.from('notifications').insert({
                  recipient_id: row.coach_id,
                  type: 'coaching_ended',
                  title: 'Coaching has ended',
                  body: 'A client\'s coaching subscription has ended, and so has the coaching relationship.',
                  data: { client_id: row.user_id },
                  read: false,
                });
                if (notifyError) {
                  console.error('stripe-webhook: coach notification failed:', sub.id,
                    notifyError.message ?? notifyError);
                }
              } catch (e) {
                console.error('stripe-webhook: coach notification failed:', e);
              }
            }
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
    return new Response(`Handler error: ${e}`, { status: 500 });
  }
});
