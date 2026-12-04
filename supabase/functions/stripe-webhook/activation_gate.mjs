// Whether a paid checkout may (re-)activate a coaching relationship (security closure
// phase 3, migration 203). Extracted from stripe-webhook/index.ts so the rule is tested.
//
// THE RULE (unchanged): a purchase made BEFORE the client ended the relationship does not
// bring it back -- a late or redelivered checkout event must not override the client's end.
// A purchase made after the end is the client paying again, and re-activates.
//
// What it trusts, and why it may: `purchasedAt` is Stripe's own session.created (server, signed
// event). `cancelledAt` is coach_client_relationships.cancelled_at, which migration 203 makes
// server-owned for every signed-in caller (stamped when the row becomes 'cancelled', pinned
// otherwise). Before 203 a coach could rewrite it to an old date and turn a redelivered purchase
// into a re-activation; that is why 203 must precede any reliance on this rule.
//
// Plain JS (no Deno APIs): runs under Deno in the function and under `node --test`.

/**
 * @param {{status?: string|null, cancelled_at?: string|null}|null|undefined} rel current row, if any
 * @param {number} purchasedAtSeconds Stripe session.created (Unix seconds)
 * @returns {{activate: boolean, reason: string}}
 */
export function activationDecision(rel, purchasedAtSeconds) {
  if (!rel) return { activate: true, reason: 'no relationship yet' };
  if (rel.status === 'cancelled') {
    const ended = rel.cancelled_at ? new Date(rel.cancelled_at).getTime() : NaN;
    if (!Number.isFinite(ended)) {
      // UNCHANGED behaviour: an ended row with no recorded end time (rows from before
      // cancelled_at was written) is re-activated by a purchase, as the webhook always did.
      // Whether to fail closed instead is an OWNER decision (a client who ended coaching long
      // ago and pays again would then not be re-linked). After 203 no signed-in caller can
      // clear cancelled_at on a cancelled row, so new rows always carry a server time.
      return { activate: true, reason: 'ended, end time unknown (legacy row; unchanged behaviour)' };
    }
    if (ended > purchasedAtSeconds * 1000) {
      return { activate: false, reason: 'purchase predates the cancellation' };
    }
  }
  return { activate: true, reason: 'purchase after any end' };
}

/**
 * The activation itself: ONE call to public.activate_paid_relationship (migration 204), which
 * decides and writes in a single INSERT ... ON CONFLICT DO UPDATE ... WHERE (independent review F,
 * F4). The previous read-then-upsert was two requests, so a client end committed between them was
 * overwritten and its cancellation record erased. activationDecision above is the reference for
 * the rule the SQL applies; the 204 replay tests the SQL against the same cases.
 *
 * Fails closed on a purchase time that is not a positive finite number of seconds: the old code
 * compared against undefined (NaN), which never "predated" an end, so it re-activated.
 *
 * @param {any} db a supabase-js client (service role)
 * @param {string} clientId
 * @param {string} coachId
 * @param {number} purchasedAtSeconds Stripe session.created (Unix seconds)
 * @param {{warn: Function}} [log]
 * @returns {Promise<{activate: boolean, reason: string}>}
 */
export async function activatePaidRelationship(db, clientId, coachId, purchasedAtSeconds, log = console) {
  if (!clientId || !coachId) throw new Error('activate relationship: client and coach are required');
  if (typeof purchasedAtSeconds !== 'number' || !Number.isFinite(purchasedAtSeconds) || purchasedAtSeconds <= 0) {
    throw new Error(`activate relationship: invalid purchase time ${String(purchasedAtSeconds)}`);
  }
  const { data, error } = await db.rpc('activate_paid_relationship', {
    p_client: clientId,
    p_coach: coachId,
    p_purchased_at: new Date(purchasedAtSeconds * 1000).toISOString(),
  });
  if (error) {
    // The SQLSTATE travels with the error (checkout_fulfilment.mjs tells a permanent 23503 from a
    // transient failure; R1-4 / R2-5).
    throw Object.assign(new Error(`activate relationship failed: ${error.message ?? error}`), { code: error.code });
  }
  if (data === 'activated') return { activate: true, reason: 'activated' };
  if (typeof data === 'string' && data.startsWith('left:')) {
    log.warn('stripe-webhook: relationship left as it is:', data, { clientId, coachId });
    return { activate: false, reason: data };
  }
  throw new Error(`activate relationship: unexpected result ${JSON.stringify(data)}`);
}
