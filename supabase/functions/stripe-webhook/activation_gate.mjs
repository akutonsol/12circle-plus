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
 * Read, decide and write as one tested unit (independent review F, F5: when only the rule was
 * tested, five mutants of the read/decide/write code in index.ts disabled the gate with every
 * test green). Behaviour is the code that lived in index.ts, moved here unchanged.
 *
 * Not atomic: the read and the upsert are two requests, so a client end committed between them
 * is overwritten (review F, F4). Closing that needs a server-side activation function, which is
 * a migration awaiting owner approval.
 *
 * @param {any} db a supabase-js client (service role)
 * @param {string} clientId
 * @param {string} coachId
 * @param {number} purchasedAtSeconds Stripe session.created (Unix seconds)
 * @param {{warn: Function}} [log]
 * @returns {Promise<{activate: boolean, reason: string}>}
 */
export async function activatePaidRelationship(db, clientId, coachId, purchasedAtSeconds, log = console) {
  const { data: rel, error } = await db
    .from('coach_client_relationships')
    .select('status, cancelled_at')
    .eq('client_id', clientId)
    .eq('coach_id', coachId)
    .maybeSingle();
  if (error) throw new Error(`read relationship failed: ${error.message}`);
  const decision = activationDecision(rel, purchasedAtSeconds);
  if (!decision.activate) {
    log.warn('stripe-webhook: relationship left as it is:', decision.reason, { clientId, coachId });
    return decision;
  }
  const { error: writeError } = await db.from('coach_client_relationships').upsert({
    client_id: clientId,
    coach_id: coachId,
    status: 'active',
  }, { onConflict: 'client_id,coach_id' });
  if (writeError) throw new Error(`activate relationship failed: ${writeError.message ?? writeError}`);
  return decision;
}
