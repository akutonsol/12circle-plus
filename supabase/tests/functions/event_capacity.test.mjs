// create-checkout event capacity (Phase 5 hardening, review R3-10; migration 222).
//   node --test supabase/tests/functions/event_capacity.test.mjs
//
// Drives eventCapacityRefusal against a fake supabase-js client, and pins (by source) that
// create-checkout asks it for a ticket BEFORE it writes the pending payment row or opens a Stripe
// session. The SQL half (the seat rule, the member trigger, the counter, the last-seat race) is
// supabase/tests/local/hardening_220_223_replay.sh.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const FN_DIR = resolve(dirname(fileURLToPath(import.meta.url)), '../../functions/create-checkout');
const MODULE = resolve(FN_DIR, 'event_capacity.mjs');

const load = async () => {
  assert.ok(existsSync(MODULE), 'create-checkout/event_capacity.mjs exists (R3-10)');
  return import(pathToFileURL(MODULE).href);
};
const fakeDb = (answer) => {
  const calls = [];
  return { calls, rpc: (fn, args) => { calls.push({ fn, args }); return Promise.resolve(answer); } };
};
const EV = '55555555-5555-4555-8555-555555555555';

test('R3-10: a full event (0 seats left) is refused 409 event_full before any checkout', async () => {
  const { eventCapacityRefusal } = await load();
  const db = fakeDb({ data: 0, error: null });
  const r = await eventCapacityRefusal(db, EV);
  assert.equal(r?.status, 409);
  assert.equal(r.body.code, 'event_full');
  assert.deepEqual(db.calls, [{ fn: 'event_seats_left', args: { p_event: EV } }]);
});

test('R3-10: seats left, or no limit (NULL), lets the checkout go on', async () => {
  const { eventCapacityRefusal } = await load();
  assert.equal(await eventCapacityRefusal(fakeDb({ data: 3, error: null }), EV), null);
  assert.equal(await eventCapacityRefusal(fakeDb({ data: null, error: null }), EV), null);
});

test('R3-10: unknown is not "free": a failed or malformed seat read answers 503', async () => {
  const { eventCapacityRefusal } = await load();
  assert.equal((await eventCapacityRefusal(fakeDb({ data: null, error: { message: 'boom' } }), EV))?.status, 503);
  for (const data of ['2', {}, NaN]) {
    assert.equal((await eventCapacityRefusal(fakeDb({ data, error: null }), EV))?.status, 503, JSON.stringify(data));
  }
});

test('R3-10 wiring: create-checkout checks capacity for a ticket before the pending payment and the Stripe session', () => {
  const src = readFileSync(resolve(FN_DIR, 'index.ts'), 'utf8');
  assert.match(src, /import \{ eventCapacityRefusal \} from '\.\/event_capacity\.mjs';/);
  const branch = src.slice(src.indexOf("} else if (kind === 'event_ticket') {"));
  const check = branch.indexOf('await eventCapacityRefusal(db, eventId)');
  const pay = branch.indexOf(".from('payments').insert(");
  assert.ok(check > 0, 'the event_ticket branch calls eventCapacityRefusal');
  assert.ok(pay > check, 'capacity is checked before the pending payment row is written');
  assert.match(branch.slice(check, check + 120), /if \(full\) return json\(full\.body, full\.status\);/);
  assert.ok(src.indexOf('await eventCapacityRefusal(') < src.indexOf('stripe.checkout.sessions.create('), 'before any Stripe session');
});
