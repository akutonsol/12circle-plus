// Checkout fulfilment for stripe-webhook: what a Checkout Session grants, and WHEN.
// (Core payment-integrity pass 2026-12-03. Moved out of index.ts so it runs under `node --test`
// against fake db/stripe clients: supabase/tests/functions/checkout_fulfilment.test.mjs.)
//
// Handles three events, all for one Checkout Session:
//   checkout.session.completed               grant iff payment_status is 'paid' or
//                                            'no_payment_required'; 'unpaid' (ACH, SEPA and other
//                                            delayed methods) grants NOTHING and is recorded as
//                                            awaiting_payment  (W2-PAY)
//   checkout.session.async_payment_succeeded the delayed payment cleared: grant, through exactly the
//                                            same path
//   checkout.session.async_payment_failed    nothing is granted; the pending payment is marked
//                                            failed and the session recorded payment_failed
//
// THE ORDER OF WRITES IS THE RETRY CONTRACT (requirement d). Every grant below is idempotent on
// its own conflict target (subscriptions.stripe_subscription_id, event_registrations
// (event_id,user_id), client_session_credits.payment_id, and 204's single-statement activation),
// and the ledger row (migration 208) is written LAST. A failure anywhere throws, the handler answers
// 500 and Stripe redelivers: with no ledger row yet, the redelivery re-runs every grant, each a no-op
// where it already happened. Were the ledger written first, a failure after it would leave a
// half-granted purchase that every redelivery then skipped.
//
// A REPLAY of a session already fulfilled or failed does nothing (the ledger is read first): a
// redelivered months-old event no longer re-registers a cancelled ticket, resets a coach's capacity
// to an old tier, or reads as a 'left' exception against a relationship the client has since ended.
// Two deliveries racing past that read are still safe: each grant is idempotent in the database,
// and record_checkout_outcome() serialises on the ledger row.
//
// Plain JS (no Deno APIs): runs under Deno in the function and under `node --test`.
import { activatePaidRelationship } from './activation_gate.mjs';

export const CHECKOUT_EVENTS = Object.freeze([
  'checkout.session.completed',
  'checkout.session.async_payment_succeeded',
  'checkout.session.async_payment_failed',
]);

const LIVE_SUBSCRIPTION = new Set(['active', 'trialing']);

/**
 * The columns a Stripe subscription writes to public.subscriptions (shared with index.ts).
 * @param {any} sub a Stripe.Subscription
 */
export function subscriptionFields(sub) {
  return {
    status: sub.status,
    stripe_price_id: sub.items?.data?.[0]?.price?.id ?? null,
    current_period_end: sub.current_period_end
      ? new Date(sub.current_period_end * 1000).toISOString()
      : null,
    cancel_at_period_end: sub.cancel_at_period_end ?? false,
  };
}

/**
 * May this event grant what the session bought? Pure; the reference for the rule.
 *
 * 'no_payment_required' fulfils, UNCHANGED from before this pass and as Stripe's own fulfilment
 * guide does (it fulfils whenever payment_status is not 'unpaid'). It means Stripe collects nothing
 * now: a subscription trial (access then follows the subscription's own status, 'trialing') or a
 * 100%-discounted total. create-checkout sets no trial, no discount and refuses a zero price, so
 * today it is reachable only through Stripe-side configuration -- an owner may choose to tighten it.
 *
 * Anything this code does not recognise grants nothing and is recorded for review (fail closed).
 *
 * @param {string} eventType
 * @param {unknown} paymentStatus session.payment_status
 * @returns {{action: 'fulfil'|'await'|'fail', reason: string, exception?: string}}
 */
export function paymentGate(eventType, paymentStatus) {
  switch (eventType) {
    case 'checkout.session.completed':
      if (paymentStatus === 'paid') return { action: 'fulfil', reason: 'paid' };
      if (paymentStatus === 'no_payment_required') {
        return { action: 'fulfil', reason: 'no payment required (unchanged behaviour)' };
      }
      if (paymentStatus === 'unpaid') {
        return { action: 'await', reason: 'completed unpaid: a delayed payment method is still processing' };
      }
      return {
        action: 'await', reason: 'unrecognised payment_status',
        exception: `checkout completed with unrecognised payment_status ${JSON.stringify(paymentStatus ?? null)}: nothing granted`,
      };
    case 'checkout.session.async_payment_succeeded':
      if (paymentStatus === 'paid') return { action: 'fulfil', reason: 'delayed payment succeeded' };
      return {
        action: 'await', reason: 'async success without a paid session',
        exception: `async_payment_succeeded with payment_status ${JSON.stringify(paymentStatus ?? null)}: nothing granted`,
      };
    case 'checkout.session.async_payment_failed':
      return { action: 'fail', reason: 'delayed payment failed' };
    default:
      throw new Error(`not a checkout event: ${String(eventType)}`);
  }
}

// R1-4 / R2-5 (Phase 5 hardening). A grant that can NEVER succeed: a foreign key refuses it (23503 --
// the purchaser's or coach's profile, or the event, no longer exists) or Stripe no longer has the
// subscription (resource_missing). Every redelivery fails the same way, so answering 500 only made
// Stripe retry for three days and then give up -- with no ledger row, so money taken was never
// flagged. Such a failure stops the grants and is recorded as an exception (needs_review) on a
// 'fulfilled' ledger row, and the handler answers 200. Every OTHER failure still throws (500 ->
// redelivery), which the retry contract above depends on.
export class PermanentGrantFailure extends Error {}
const PERMANENT_SQLSTATES = new Set(['23503']);

// supabase-js reports a failed write as `{ error }`; every write here is checked (see index.ts).
async function must(write, what) {
  const { error } = await write;
  if (error) {
    const msg = `${what} failed: ${error.message ?? error}`;
    if (PERMANENT_SQLSTATES.has(error.code)) {
      throw new PermanentGrantFailure(`${msg} (SQLSTATE ${error.code}: a row it names no longer exists)`);
    }
    throw new Error(msg);
  }
}

const SUBSCRIPTION_KINDS = new Set(['coach', 'coach_plan', 'self_guided', 'ai_guided', 'package_monthly']);
const KNOWN_KINDS = new Set([...SUBSCRIPTION_KINDS, 'event_ticket', 'package']);
const asUuid = (v) => (typeof v === 'string' && v !== '' ? v : null);

/**
 * Handle one verified Checkout Session event. Throws on any failed read/write (-> 500, Stripe
 * redelivers); returns a description of what happened otherwise (-> 200).
 *
 * @param {{db: any, stripe: any, event: any, log?: {warn: Function, error: Function}}} deps
 * @returns {Promise<{outcome: string, relationship_outcome?: string|null, exception?: string|null}>}
 */
export async function handleCheckoutEvent({ db, stripe, event, log = console }) {
  const session = event?.data?.object;
  if (!event?.id || !event?.type) throw new Error('checkout event without an id or type');
  if (!session?.id) throw new Error('checkout event without a session id');
  const gate = paymentGate(event.type, session.payment_status);   // throws on a non-checkout event

  const meta = session.metadata ?? {};
  const kind = meta.kind;
  if (!KNOWN_KINDS.has(kind)) {
    // Unchanged: a session this app did not create (no kind) grants nothing and is not recorded.
    log.warn('stripe-webhook: checkout session with no 12 Circle kind ignored:', session.id);
    return { outcome: 'ignored' };
  }

  const record = async (state, { relationship_outcome = null, exception = null } = {}) => {
    const { data, error } = await db.rpc('record_checkout_outcome', {
      p_session: session.id,
      p_state: state,
      p_event_id: event.id,
      p_event_type: event.type,
      p_kind: kind,
      p_user: asUuid(meta.user_id),
      p_coach: asUuid(meta.coach_id),
      p_payment: asUuid(meta.payment_id),
      p_amount_total: Number.isFinite(session.amount_total) ? session.amount_total : null,
      p_currency: session.currency ?? null,
      p_payment_status: session.payment_status ?? null,
      p_relationship_outcome: relationship_outcome,
      p_exception: exception,
    });
    if (error) throw new Error(`record checkout outcome failed: ${error.message ?? error}`);
    if (typeof data !== 'string') throw new Error(`record checkout outcome: unexpected result ${JSON.stringify(data)}`);
    if (data.startsWith('contradicted:')) {
      log.error('stripe-webhook: NEEDS REVIEW -- Stripe contradicted a recorded checkout outcome:', data, session.id, event.id);
    } else if (exception) {
      log.error('stripe-webhook: NEEDS REVIEW -- paid checkout not fully granted:', exception, session.id, event.id);
    }
    return { outcome: data, relationship_outcome, exception };
  };

  // Replays of a finished session do nothing -- unless Stripe now says the opposite, which is
  // recorded (never acted on) for review.
  const { data: prior, error: priorError } = await db.from('stripe_checkout_ledger')
    .select('state')
    .eq('checkout_session_id', session.id)
    .maybeSingle();
  if (priorError) throw new Error(`read checkout ledger failed: ${priorError.message ?? priorError}`);
  if (prior?.state === 'fulfilled' || prior?.state === 'payment_failed') {
    const contradicts = (prior.state === 'fulfilled' && gate.action === 'fail')
      || (prior.state === 'payment_failed' && gate.action === 'fulfil');
    if (contradicts) return await record(gate.action === 'fail' ? 'payment_failed' : 'fulfilled');
    return { outcome: `already ${prior.state}` };
  }

  if (gate.action === 'await') {
    // Nothing is granted and the pending payment row is left 'pending' (it is not paid). The
    // ledger says why. A later async_payment_succeeded / _failed decides.
    return await record('awaiting_payment', { exception: gate.exception ?? null });
  }

  if (gate.action === 'fail') {
    if (meta.payment_id) {
      // Only a payment still pending becomes failed: never a paid one.
      await must(db.from('payments').update({ status: 'failed' })
        .eq('id', meta.payment_id)
        .eq('status', 'pending'), 'mark payment failed');
    }
    return await record('payment_failed');
  }

  const progress = { exceptions: [], relationshipOutcome: null };
  let granted;
  try {
    granted = await fulfil(db, stripe, session, meta, kind, progress);
  } catch (e) {
    if (!(e instanceof PermanentGrantFailure)) throw e;      // transient: 500, Stripe redelivers
    progress.exceptions.push(`paid, but not granted: ${e.message}; not retried, needs review`);
    granted = { relationship_outcome: progress.relationshipOutcome, exception: progress.exceptions.join('; ') };
  }
  return await record('fulfilled', granted);
}

// The grants. Unchanged from index.ts except: capacity follows the same "live subscription" rule
// as the relationship, a coaching activation that is 'left' is reported, and credits are never
// granted without the payment id that makes the grant idempotent.
async function fulfil(db, stripe, session, meta, kind, progress = { exceptions: [], relationshipOutcome: null }) {
  const exceptions = progress.exceptions;

  // Activates the coaching relationship a purchase pays for -- but never undoes a cancellation
  // that happened AFTER the purchase. Read, decide and write live in activation_gate.mjs / 204.
  async function activateRelationship(clientId, coachId, purchasedAt) {
    let d;
    try {
      d = await activatePaidRelationship(db, clientId, coachId, purchasedAt);
    } catch (e) {
      if (PERMANENT_SQLSTATES.has(e?.code)) {
        throw new PermanentGrantFailure(`${e.message} (SQLSTATE ${e.code}: the client's or coach's account no longer exists)`);
      }
      throw e;
    }
    progress.relationshipOutcome = d.activate ? 'activated' : d.reason;
    if (!d.activate) exceptions.push(`paid, but the coaching relationship was not activated (${d.reason})`);
    return d;
  }

  const isSubscription = kind === 'coach' || kind === 'coach_plan' ||
    kind === 'self_guided' || kind === 'ai_guided' || kind === 'package_monthly';

  if (isSubscription) {
    // Pull the subscription to capture status + period end.
    const subId = session.subscription;
    if (typeof subId !== 'string' || subId === '') throw new Error('subscription checkout without a subscription id');
    let sub;
    try {
      sub = await stripe.subscriptions.retrieve(subId);
    } catch (e) {
      if (e?.code === 'resource_missing') {
        throw new PermanentGrantFailure(`subscription ${subId} not found at Stripe (resource_missing)`);
      }
      throw e;
    }
    const coachScoped = kind === 'coach' || kind === 'package_monthly';
    const subscriptionRow = {
      user_id: meta.user_id,
      kind,
      coach_id: coachScoped ? meta.coach_id : null,
      plan_tier: kind === 'coach_plan' ? meta.plan_tier : null,
      stripe_subscription_id: subId,
      // Connect split (coaching subs only).
      ...(coachScoped ? {
        service_id: meta.service_id || null,
        client_source: meta.client_source ?? null,
        commission_rate: meta.commission_rate ? Number(meta.commission_rate) : null,
        platform_fee: meta.platform_fee ? Number(meta.platform_fee) : null,
        coach_payout: meta.coach_payout ? Number(meta.coach_payout) : null,
        stripe_account_id: meta.stripe_account_id ?? null,
      } : {}),
      ...subscriptionFields(sub),
    };
    // PAY-N2 (core follow-ups 2026-12-03). Two checked writes instead of one upsert: create the row
    // if it is absent, then bring it up to date UNLESS it is already 'canceled'. The read above can
    // be answered while the subscription is live and a `customer.subscription.deleted` delivery can
    // mark the row canceled before this write lands; a plain upsert then wrote the stale 'active'
    // back over the cancellation. 'canceled' is terminal in Stripe -- the same rule K-23 applies to a
    // late `updated` event in index.ts -- so no write from a checkout may revive it. Both writes are
    // idempotent on stripe_subscription_id, so the retry contract above is unchanged.
    await must(db.from('subscriptions').upsert(subscriptionRow,
      { onConflict: 'stripe_subscription_id', ignoreDuplicates: true }), 'record subscription');
    await must(db.from('subscriptions').update(subscriptionRow)
      .eq('stripe_subscription_id', subId)
      .neq('status', 'canceled'), 'record subscription');

    // A client->coach subscription also activates the coaching relationship
    // -- only while the subscription is actually live.
    if (coachScoped && meta.coach_id && LIVE_SUBSCRIPTION.has(sub.status)) {
      await activateRelationship(meta.user_id, meta.coach_id, session.created);
    } else if (coachScoped && meta.coach_id) {
      // R2-F9 (payment review 2): paid, but Stripe reports the subscription not live (incomplete,
      // past_due, ...). Activation policy is unchanged -- nothing is activated -- but this session
      // is recorded 'fulfilled' and nothing activates it later when the subscription recovers, so
      // it is flagged for review instead of passing silently.
      exceptions.push(`paid, but the subscription was ${sub.status} at fulfilment: the coaching relationship was not activated`);
    }

    // A coach platform plan sets the coach's client capacity -- like the relationship above, only
    // while Stripe reports the plan live (a late delivery for a plan already ended raised it).
    if (kind === 'coach_plan' && LIVE_SUBSCRIPTION.has(sub.status)) {
      const limits = { starter: 25, growth: 100, elite: 100000 };
      await must(db.from('user_profiles')
        .update({ max_clients: limits[meta.plan_tier ?? 'starter'] ?? 25 })
        .eq('id', meta.user_id), 'set coach capacity');
    }
  } else if (kind === 'event_ticket') {
    // Mark the pending payment paid and grant the registration.
    if (meta.payment_id) {
      await must(db.from('payments').update({
        status: 'paid',
        stripe_payment_intent_id: session.payment_intent ?? null,
      }).eq('id', meta.payment_id), 'mark ticket payment paid');
    }
    // R5-F7 (integration review 5): create the registration if it is absent; on an existing one
    // record ONLY that it is paid. The upsert's DO UPDATE wrote status 'registered' over whatever
    // the row held, so a late grant reset a checked-in ('attended') registration. Both writes are
    // idempotent on (event_id, user_id).
    await must(db.from('event_registrations').upsert({
      event_id: meta.event_id,
      user_id: meta.user_id,
      status: 'registered',
      paid: true,
      payment_id: meta.payment_id || null,
    }, { onConflict: 'event_id,user_id', ignoreDuplicates: true }), 'grant event registration');
    await must(db.from('event_registrations')
      .update({ paid: true, payment_id: meta.payment_id || null })
      .eq('event_id', meta.event_id)
      .eq('user_id', meta.user_id), 'grant event registration');
  } else if (kind === 'package') {
    // One-time package (per_session / bulk). Mark paid, activate the
    // coaching relationship, and grant session credits if any.
    if (meta.payment_id) {
      await must(db.from('payments').update({
        status: 'paid',
        stripe_payment_intent_id: session.payment_intent ?? null,
      }).eq('id', meta.payment_id), 'mark package payment paid');
    }
    if (meta.coach_id) {
      await activateRelationship(meta.user_id, meta.coach_id, session.created);
    }
    const sessions = Number(meta.sessions ?? 0);
    if (sessions > 0 && meta.coach_id && !meta.payment_id) {
      // A grant with no payment_id has no conflict target (NULLs are distinct), so every
      // redelivery would mint the sessions again. create-checkout now refuses to open a session
      // without its pending payment row; one that predates that is recorded for review instead.
      exceptions.push(`paid, but ${sessions} session credit(s) not granted: no payment record to key the grant on`);
    } else if (sessions > 0 && meta.coach_id) {
      // I-PAY-01. Stripe delivers at least once and retries every
      // non-2xx, so a redelivery used to grant the sessions again — the
      // one write in this handler without a conflict target, while
      // payments, subscriptions, coach_client_relationships and
      // event_registrations were all already idempotent.
      //
      // ignoreDuplicates (ON CONFLICT DO NOTHING) rather than a merge:
      // this grant is money the client has already been given, and
      // sessions_used may have advanced since. A redelivery must be a
      // complete no-op, not a rewrite of a block that is being consumed.
      //
      // The conflict target is the unique index migration 131 adds on
      // payment_id. It is only reachable when payment_id is present —
      // Postgres treats NULLs as distinct — which is why the branch above
      // refuses a grant without one.
      const grant = db.from('client_session_credits').upsert({
        client_id: meta.user_id,
        coach_id: meta.coach_id,
        package_id: meta.package_id || null,
        payment_id: meta.payment_id || null,
        sessions_total: sessions,
      }, { onConflict: 'payment_id', ignoreDuplicates: true });
      await must(grant, 'grant session credits');
    }
  }

  return {
    relationship_outcome: progress.relationshipOutcome,
    exception: exceptions.length ? exceptions.join('; ') : null,
  };
}
