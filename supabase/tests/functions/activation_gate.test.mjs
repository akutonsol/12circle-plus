// stripe-webhook activation rule (security closure phase 3, migration 203).
//   node --test supabase/tests/functions/activation_gate.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';
import { activationDecision, activatePaidRelationship } from '../../functions/stripe-webhook/activation_gate.mjs';

const INDEX = resolve(dirname(fileURLToPath(import.meta.url)), '../../functions/stripe-webhook/index.ts');
// The checkout grants (and with them every activation call) moved from index.ts into
// checkout_fulfilment.mjs (payment integrity, 2026-12-03). The wiring pins below follow them there,
// unchanged in what they assert; index.ts is still checked for having no activation path of its own.
const CHECKOUT = resolve(dirname(INDEX), 'checkout_fulfilment.mjs');
const t = (iso) => Math.floor(new Date(iso).getTime() / 1000);

test("a late or redelivered purchase made BEFORE the client's end does not bring it back", () => {
  const d = activationDecision({ status: 'cancelled', cancelled_at: '2026-12-02T10:00:00Z' }, t('2026-12-01T09:00:00Z'));
  assert.equal(d.activate, false);
});

test('a purchase AFTER the end re-activates (the client paid again)', () => {
  assert.equal(activationDecision({ status: 'cancelled', cancelled_at: '2026-12-01T10:00:00Z' }, t('2026-12-02T09:00:00Z')).activate, true);
});

test('no relationship yet, or an active/pending one: activate', () => {
  assert.equal(activationDecision(null, t('2026-12-02T09:00:00Z')).activate, true);
  assert.equal(activationDecision({ status: 'pending', cancelled_at: null }, t('2026-12-02T09:00:00Z')).activate, true);
  assert.equal(activationDecision({ status: 'active', cancelled_at: null }, t('2026-12-02T09:00:00Z')).activate, true);
});

test('legacy cancelled row with no end time: unchanged behaviour (activate), flagged as an owner decision', () => {
  const d = activationDecision({ status: 'cancelled', cancelled_at: null }, t('2026-12-02T09:00:00Z'));
  assert.equal(d.activate, true);
  assert.match(d.reason, /legacy row/);
});

// Independent review F, F5 then F4: the activation is ONE call to the atomic database function
// (migration 204). These tests drive activatePaidRelationship against a fake client and pin
// exactly what it sends; supabase/tests/local/webhook_activation_204_replay.sh tests the SQL.
function fakeDb({ data = 'activated', error = null } = {}) {
  const calls = { from: [], rpc: [] };
  const db = {
    from(table) { calls.from.push(table); throw new Error(`unexpected table access: ${table}`); },
    rpc(fn, args) { calls.rpc.push({ fn, args }); return Promise.resolve({ data, error }); },
  };
  return { db, calls };
}
const quiet = { warn() {} };
const PURCHASE = t('2026-12-03T09:00:00Z');

test('module: one atomic call for exactly this pair, with the purchase time as an ISO instant', async () => {
  const { db, calls } = fakeDb();
  const d = await activatePaidRelationship(db, 'client-1', 'coach-1', PURCHASE, quiet);
  assert.equal(d.activate, true);
  assert.deepEqual(calls.rpc, [{
    fn: 'activate_paid_relationship',
    args: { p_client: 'client-1', p_coach: 'coach-1', p_purchased_at: '2026-12-03T09:00:00.000Z' },
  }]);
  assert.deepEqual(calls.from, [], 'no separate read or write of the table (the F4 race)');
});

test("module: the database's refusal is reported, not overridden", async () => {
  const { db, calls } = fakeDb({ data: 'left: purchase predates the cancellation' });
  const warned = [];
  const d = await activatePaidRelationship(db, 'client-1', 'coach-1', PURCHASE, { warn: (...a) => warned.push(a) });
  assert.equal(d.activate, false);
  assert.match(d.reason, /predates the cancellation/);
  assert.equal(calls.rpc.length, 1, 'no retry, no second write');
  assert.equal(warned.length, 1);
});

test('module: a failed call throws (500, so Stripe redelivers)', async () => {
  const { db } = fakeDb({ data: null, error: { message: 'denied' } });
  await assert.rejects(activatePaidRelationship(db, 'client-1', 'coach-1', PURCHASE, quiet), /activate relationship failed: denied/);
});

test('module: an unexpected result throws rather than being read as success', async () => {
  for (const data of [null, '', 'ok', true, { status: 'active' }]) {
    const { db } = fakeDb({ data });
    await assert.rejects(activatePaidRelationship(db, 'client-1', 'coach-1', PURCHASE, quiet), /unexpected result/, JSON.stringify(data));
  }
});

test('module: a missing, malformed or non-positive purchase time fails closed before any call', async () => {
  for (const bad of [undefined, null, NaN, Infinity, -1, 0, '1764752400', '2026-12-03']) {
    const { db, calls } = fakeDb();
    await assert.rejects(activatePaidRelationship(db, 'client-1', 'coach-1', bad, quiet), /invalid purchase time/, String(bad));
    assert.equal(calls.rpc.length, 0, String(bad));
  }
});

test('module: a missing client or coach fails before any call', async () => {
  for (const [c, k] of [[undefined, 'coach-1'], ['client-1', undefined], ['', 'coach-1'], ['client-1', null]]) {
    const { db, calls } = fakeDb();
    await assert.rejects(activatePaidRelationship(db, c, k, PURCHASE, quiet), /client and coach are required/);
    assert.equal(calls.rpc.length, 0);
  }
});

test('module: activation_gate.mjs has no direct table write left (no alternate path)', () => {
  const src = readFileSync(resolve(dirname(INDEX), 'activation_gate.mjs'), 'utf8');
  assert.doesNotMatch(src, /\.from\(\s*['"]coach_client_relationships['"]/);
  assert.doesNotMatch(src, /\.upsert\(|\.insert\(|\.update\(/);
});

test('wiring: the checkout handler activates only through the tested module', () => {
  const src = readFileSync(CHECKOUT, 'utf8');
  const fn = src.slice(src.indexOf('async function activateRelationship'));
  const body = fn.slice(0, fn.indexOf('\n  }\n'));
  assert.match(body, /await activatePaidRelationship\(db, clientId, coachId, purchasedAt\);/);
  // index.ts no longer activates at all; it hands checkout events to the module.
  assert.doesNotMatch(readFileSync(INDEX, 'utf8'), /activatePaidRelationship|activateRelationship\(/);
  // No other write to coach_client_relationships in either file may set it active (review F, M3).
  for (const file of [INDEX, CHECKOUT]) {
    const writes = readFileSync(file, 'utf8').split(".from('coach_client_relationships')").slice(1).map((rest) => rest.slice(0, rest.indexOf(';')));
    // (A filter such as .eq('status', 'active') is fine; setting status to 'active' is not.)
    for (const w of writes) assert.doesNotMatch(w, /status\s*:\s*['"]active['"]/, w);
  }
});

test("wiring: every activation passes Stripe's own session.created, never the current time", () => {
  const src = readFileSync(CHECKOUT, 'utf8');
  // (every call site; the declaration `async function activateRelationship(clientId, ...)` is not one)
  const calls = [...src.matchAll(/(?<!function )activateRelationship\(([^)]*)\)/g)].map((m) => m[1]);
  assert.ok(calls.length >= 1, 'call sites found');
  for (const args of calls) assert.match(args, /session\.created\s*$/, args);
});

test('wiring: no stripe-webhook source upserts or inserts coach_client_relationships', () => {
  const dir = dirname(INDEX);
  for (const name of ['index.ts', 'activation_gate.mjs', 'current_subscription.mjs', 'checkout_fulfilment.mjs']) {
    const src = readFileSync(resolve(dir, name), 'utf8');
    for (const part of src.split(/\.from\(\s*['"]coach_client_relationships['"]\s*\)/).slice(1)) {
      const stmt = part.slice(0, part.indexOf(';'));
      assert.doesNotMatch(stmt, /^\s*\.(upsert|insert)\(/, `${name}: ${stmt.slice(0, 80)}`);
    }
  }
});

test('wiring: a subscription checkout activates only while Stripe reports it live', () => {
  const src = readFileSync(CHECKOUT, 'utf8');
  const i = src.indexOf("activateRelationship(meta.user_id, meta.coach_id, session.created)");
  assert.ok(i > 0);
  const guard = src.slice(Math.max(0, i - 200), i);
  assert.match(guard, /LIVE_SUBSCRIPTION\.has\(sub\.status\)/);
  assert.match(src, /const LIVE_SUBSCRIPTION = new Set\(\['active', 'trialing'\]\)/);
});
