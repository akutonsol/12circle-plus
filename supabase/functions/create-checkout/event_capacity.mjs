// Event capacity for create-checkout (Phase 5 hardening, review R3-10; migration 222).
// A ticket checkout is not opened for an event whose seats are all held: create-checkout used to sell
// a ticket whatever the count, and nothing enforced max_capacity anywhere. The seat rule lives in SQL
// (public.event_seats_left / event_registration_holds_seat, migration 222) so the database trigger and
// this check read the same thing. This is the early refusal only: a session opened before the last seat
// went can still complete, and what happens to that paid ticket (waitlist / refund) is the owner's
// (NEW-EVENT-FULL) -- the webhook's paid grant is deliberately not refused by the database.
//
// Plain JS (no Deno APIs): runs under Deno in the function and under `node --test`
// (supabase/tests/functions/event_capacity.test.mjs).

/**
 * @param {any} db a supabase-js client (service role)
 * @param {string} eventId
 * @returns {Promise<null | {status: number, body: Record<string, unknown>}>} null = go on; otherwise the
 *   response create-checkout answers (409 full, 503 when the seats cannot be read -- unknown is not "free")
 */
export async function eventCapacityRefusal(db, eventId) {
  const { data, error } = await db.rpc('event_seats_left', { p_event: eventId });
  if (error) return { status: 503, body: { error: 'Could not start checkout. Try again.' } };
  if (data === null || data === undefined) return null;          // no limit (or no such event: 404 later)
  if (typeof data !== 'number' || !Number.isFinite(data)) {
    return { status: 503, body: { error: 'Could not start checkout. Try again.' } };
  }
  if (data <= 0) return { status: 409, body: { error: 'This event is full.', code: 'event_full' } };
  return null;
}
