// DRAFT for owner decision OD-27 (review A A-9; payment review H P3-8). NOT wired into any function,
// NOT approved. Two live coach-scoped subscriptions for one client/coach pair (a 'coach' subscription
// and a 'package_monthly' subscription to the same coach -- create-checkout's K-08 compares only
// same-kind products) and the end of EITHER ends the coaching relationship
// (stripe-webhook/index.ts customer.subscription.deleted branch), while the other still bills.
//
// This module holds:
//   * todayEndOnDeleted   -- a line-for-line transcription of index.ts:144-163 (the reproduction
//                            baseline; it is what runs today);
//   * variantA_endOnDeleted   -- A: do not end the relationship while another live coach-scoped
//                                subscription for the same pair still pays (review A's proposed
//                                default, OD-A4);
//   * variantB_checkoutConflict -- B: refuse at checkout any second live coach-scoped subscription
//                                  for the same pair (coach <-> package_monthly, either order);
//   * variantC_supersedeOlder -- C: when a new coach-scoped subscription becomes live, schedule every
//                                older live one for the same pair to cancel at its period end (no
//                                refund, no proration: payment decisions stay with the owner). C needs
//                                A's end gate as well, or the older one's end still ends coaching.
// Plain JavaScript so node's test runner exercises it unchanged: coach_scoped_subscriptions.test.mjs.

export const COACH_SCOPED = ['coach', 'package_monthly'];
// "Still pays": the statuses create-checkout's K-08 already treats as live, minus 'incomplete'
// (never paid yet) -- 'unpaid' and 'past_due' still hold the client's billing relationship open.
export const STILL_PAYING = ['active', 'trialing', 'past_due', 'unpaid'];

async function readEnded(db, stripeSubId) {
  const { data: row, error } = await db.from('subscriptions')
    .select('user_id, kind, coach_id')
    .eq('stripe_subscription_id', stripeSubId)
    .maybeSingle();
  if (error) throw new Error(`read ended subscription failed: ${error.message}`);
  return row;
}

async function endRelationship(db, row) {
  const { data: ended, error } = await db.from('coach_client_relationships')
    .update({ status: 'cancelled', cancelled_by: 'billing', cancel_reason: 'subscription_ended',
              cancelled_at: new Date().toISOString() })
    .eq('client_id', row.user_id)
    .eq('coach_id', row.coach_id)
    .eq('status', 'active')
    .select('id');
  if (error) throw new Error(`end coaching relationship failed: ${error.message ?? error}`);
  return (ended?.length ?? 0) > 0;
}

// TODAY (index.ts:144-163, transcribed): any coach-scoped subscription ending ends the coaching.
export async function todayEndOnDeleted(db, stripeSubId) {
  const row = await readEnded(db, stripeSubId);
  const coachScoped = row?.kind === 'coach' || row?.kind === 'package_monthly';
  if (!(coachScoped && row?.coach_id && row?.user_id)) return { ended: false, reason: 'not coach-scoped' };
  return { ended: await endRelationship(db, row), reason: 'subscription ended' };
}

// The other live coach-scoped subscriptions of the pair, excluding the one that ended.
export async function otherPayingCoachScoped(db, row, endedStripeSubId) {
  const { data, error } = await db.from('subscriptions')
    .select('id, kind, status, stripe_subscription_id')
    .eq('user_id', row.user_id)
    .eq('coach_id', row.coach_id)
    .in('kind', COACH_SCOPED)
    .in('status', STILL_PAYING)
    .neq('stripe_subscription_id', endedStripeSubId);
  // Unknown is not "none": a failed read must not end coaching a client still pays for. Throw ->
  // the webhook answers 500 and Stripe retries.
  if (error) throw new Error(`read other coach-scoped subscriptions failed: ${error.message}`);
  return data ?? [];
}

// A: keep the relationship while another coach-scoped subscription for the pair still pays.
export async function variantA_endOnDeleted(db, stripeSubId) {
  const row = await readEnded(db, stripeSubId);
  const coachScoped = row?.kind === 'coach' || row?.kind === 'package_monthly';
  if (!(coachScoped && row?.coach_id && row?.user_id)) return { ended: false, reason: 'not coach-scoped' };
  const others = await otherPayingCoachScoped(db, row, stripeSubId);
  if (others.length > 0) return { ended: false, reason: 'another coach-scoped subscription still pays', others };
  return { ended: await endRelationship(db, row), reason: 'last coach-scoped subscription ended' };
}

// B: create-checkout refuses a second live coach-scoped subscription for the same pair.
// Returns null (go ahead) or the 409 body create-checkout would answer. `kind` is the requested
// kind; `coachId` the coach of the requested product (the package's coach for package_monthly).
export const CHECKOUT_LIVE = ['active', 'trialing', 'past_due', 'incomplete', 'unpaid'];
export async function variantB_checkoutConflict(db, userId, coachId, kind) {
  if (!COACH_SCOPED.includes(kind) || !coachId) return null;
  const { data, error } = await db.from('subscriptions')
    .select('id, kind, status')
    .eq('user_id', userId)
    .eq('coach_id', coachId)
    .in('kind', COACH_SCOPED)
    .in('status', CHECKOUT_LIVE)
    .limit(1)
    .maybeSingle();
  if (error) return { status: 503, error: 'Could not check your current subscriptions. Try again.' };
  if (!data) return null;
  return { status: 409, code: 'already_subscribed', subscriptionId: data.id, existingKind: data.kind,
           existingStatus: data.status,
           error: 'You already pay this coach. Change or cancel that subscription first.' };
}

// C: a new coach-scoped subscription supersedes the older ones of the pair at their period end.
export async function variantC_supersedeOlder(db, stripe, newRow) {
  if (!COACH_SCOPED.includes(newRow?.kind) || !newRow?.coach_id || !newRow?.user_id) return [];
  const others = await otherPayingCoachScoped(db, newRow, newRow.stripe_subscription_id);
  const scheduled = [];
  for (const o of others) {
    if (!o.stripe_subscription_id) continue;
    await stripe.subscriptions.update(o.stripe_subscription_id, { cancel_at_period_end: true });
    scheduled.push(o.stripe_subscription_id);
  }
  return scheduled;
}
