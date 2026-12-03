// OD-27 drafts: reproduction + variants.  node --test supabase/proposed/od27/
// OD27_MODULE may point at a mutated copy (mutation testing); defaults to the draft module.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const HERE = dirname(fileURLToPath(import.meta.url));
const M = await import(pathToFileURL(process.env.OD27_MODULE ?? resolve(HERE, 'coach_scoped_subscriptions.mjs')).href);

const CLIENT = '11111111-1111-4111-8111-111111111111';
const COACH = '22222222-2222-4222-8222-222222222222';
const COACH2 = '33333333-3333-4333-8333-333333333333';

// In-memory supabase-js stand-in: tables are arrays of rows; eq / neq / in filters; select,
// update, maybeSingle, limit. `fail` names a table whose reads answer {error}.
function fakeDb(tables, { fail = new Set() } = {}) {
  function builder(table) {
    const q = { op: 'select', patch: null, filters: [], lim: null };
    const match = (r) => q.filters.every(([op, c, v]) =>
      op === 'eq' ? r[c] === v : op === 'neq' ? r[c] !== v : v.includes(r[c]));
    const run = () => {
      if (fail.has(table) && q.op === 'select') return { data: null, error: { message: `${table} boom` } };
      const rows = (tables[table] ?? []).filter(match);
      if (q.op === 'update') rows.forEach((r) => Object.assign(r, q.patch));
      return { data: q.lim ? rows.slice(0, q.lim) : rows, error: null };
    };
    const b = {
      select() { return b; },
      update(p) { q.op = 'update'; q.patch = p; return b; },
      eq(c, v) { q.filters.push(['eq', c, v]); return b; },
      neq(c, v) { q.filters.push(['neq', c, v]); return b; },
      in(c, v) { q.filters.push(['in', c, v]); return b; },
      limit(n) { q.lim = n; return b; },
      maybeSingle() { const r = run(); return Promise.resolve(r.error ? r : { data: r.data[0] ?? null, error: null }); },
      then(res, rej) { return Promise.resolve(run()).then(res, rej); },
    };
    return b;
  }
  return { from: builder };
}

// Two live coach-scoped subscriptions for one pair: the OD-27 shape (K-08 compares same kind only).
function twoLive({ s1 = 'active', s2 = 'active' } = {}) {
  return {
    subscriptions: [
      { id: 'r1', user_id: CLIENT, coach_id: COACH, kind: 'coach', status: s1, stripe_subscription_id: 'sub_coach' },
      { id: 'r2', user_id: CLIENT, coach_id: COACH, kind: 'package_monthly', status: s2, stripe_subscription_id: 'sub_pkg' },
    ],
    coach_client_relationships: [{ id: 'rel', client_id: CLIENT, coach_id: COACH, status: 'active' }],
  };
}
const ended = (t, id) => { t.subscriptions.find((s) => s.stripe_subscription_id === id).status = 'canceled'; };
const rel = (t) => t.coach_client_relationships[0].status;

test('REPRO (today, index.ts:144-163): ending one of two live coach-scoped subscriptions ends coaching while the other still bills', async () => {
  const t = twoLive(); ended(t, 'sub_pkg');
  const r = await M.todayEndOnDeleted(fakeDb(t), 'sub_pkg');
  assert.equal(r.ended, true);
  assert.equal(rel(t), 'cancelled');
  assert.equal(t.subscriptions.find((s) => s.kind === 'coach').status, 'active', 'the coach subscription still bills');
});

test('A1: the relationship stays while the other coach-scoped subscription still pays', async () => {
  const t = twoLive(); ended(t, 'sub_pkg');
  const r = await M.variantA_endOnDeleted(fakeDb(t), 'sub_pkg');
  assert.equal(r.ended, false);
  assert.equal(rel(t), 'active');
  assert.deepEqual(r.others.map((o) => o.stripe_subscription_id), ['sub_coach']);
});

test('A2: the last coach-scoped subscription ending still ends coaching (owner decision 2 unchanged)', async () => {
  const t = twoLive(); ended(t, 'sub_pkg');
  const db = fakeDb(t);
  await M.variantA_endOnDeleted(db, 'sub_pkg');
  ended(t, 'sub_coach');
  const r = await M.variantA_endOnDeleted(db, 'sub_coach');
  assert.equal(r.ended, true);
  assert.equal(rel(t), 'cancelled');
});

test('A3: past_due / unpaid count as still paying; incomplete and canceled do not', async () => {
  for (const [s1, keeps] of [['past_due', true], ['unpaid', true], ['trialing', true], ['incomplete', false], ['canceled', false]]) {
    const t = twoLive({ s1 }); ended(t, 'sub_pkg');
    await M.variantA_endOnDeleted(fakeDb(t), 'sub_pkg');
    assert.equal(rel(t), keeps ? 'active' : 'cancelled', `other subscription ${s1}`);
  }
});

test('A4: a failed read of the other subscriptions throws (500 -> Stripe retries); nothing is ended', async () => {
  const t = twoLive(); ended(t, 'sub_pkg');
  let calls = 0;
  const base = fakeDb(t);
  const db = { from: (tbl) => {
    if (tbl === 'subscriptions' && ++calls === 2) return fakeDb(t, { fail: new Set(['subscriptions']) }).from(tbl);
    return base.from(tbl);
  } };
  await assert.rejects(M.variantA_endOnDeleted(db, 'sub_pkg'), /read other coach-scoped subscriptions failed/);
  assert.equal(rel(t), 'active');
});

test('A5: a single coach-scoped subscription ending behaves exactly as today', async () => {
  const t = twoLive(); t.subscriptions.pop(); ended(t, 'sub_coach');
  const r = await M.variantA_endOnDeleted(fakeDb(t), 'sub_coach');
  assert.equal(r.ended, true);
  assert.equal(rel(t), 'cancelled');
});

test('A6: another coach\'s live subscription does not keep this pair\'s coaching', async () => {
  const t = twoLive(); t.subscriptions[0].coach_id = COACH2; ended(t, 'sub_pkg');
  await M.variantA_endOnDeleted(fakeDb(t), 'sub_pkg');
  assert.equal(rel(t), 'cancelled');
});

test('B1: checkout refuses a monthly package from a coach the client already subscribes to', async () => {
  const t = twoLive(); t.subscriptions.pop();
  const r = await M.variantB_checkoutConflict(fakeDb(t), CLIENT, COACH, 'package_monthly');
  assert.equal(r.status, 409);
  assert.equal(r.code, 'already_subscribed');
  assert.equal(r.existingKind, 'coach');
});

test('B2: and the reverse (a coach subscription while a monthly package of that coach is live)', async () => {
  const t = twoLive(); t.subscriptions.shift();
  const r = await M.variantB_checkoutConflict(fakeDb(t), CLIENT, COACH, 'coach');
  assert.equal(r.status, 409);
  assert.equal(r.existingKind, 'package_monthly');
});

test('B3: another coach, an ended subscription, or a non-coach-scoped product go ahead', async () => {
  const t = twoLive(); t.subscriptions.pop();
  assert.equal(await M.variantB_checkoutConflict(fakeDb(t), CLIENT, COACH2, 'package_monthly'), null);
  assert.equal(await M.variantB_checkoutConflict(fakeDb(t), CLIENT, COACH, 'self_guided'), null);
  t.subscriptions[0].status = 'canceled';
  assert.equal(await M.variantB_checkoutConflict(fakeDb(t), CLIENT, COACH, 'package_monthly'), null);
});

test('B4: unknown is not "none": a failed check answers 503, never a second charge', async () => {
  const r = await M.variantB_checkoutConflict(fakeDb(twoLive(), { fail: new Set(['subscriptions']) }), CLIENT, COACH, 'coach');
  assert.equal(r.status, 503);
});

test('C1: a new coach-scoped subscription schedules the older one of the pair to end at its period end', async () => {
  const t = twoLive();
  const calls = [];
  const stripe = { subscriptions: { update: async (id, p) => { calls.push([id, p]); } } };
  const out = await M.variantC_supersedeOlder(fakeDb(t), stripe, t.subscriptions[1]);
  assert.deepEqual(out, ['sub_coach']);
  assert.deepEqual(calls, [['sub_coach', { cancel_at_period_end: true }]]);
});

test('C2: with A\'s gate, the superseded one ending later does not end coaching', async () => {
  const t = twoLive();
  const stripe = { subscriptions: { update: async () => {} } };
  await M.variantC_supersedeOlder(fakeDb(t), stripe, t.subscriptions[1]);
  ended(t, 'sub_coach');
  await M.variantA_endOnDeleted(fakeDb(t), 'sub_coach');
  assert.equal(rel(t), 'active');
});

test('C3: nothing to supersede -> no Stripe call; another coach\'s subscription is never touched', async () => {
  const t = twoLive(); t.subscriptions[0].coach_id = COACH2;
  const calls = [];
  const stripe = { subscriptions: { update: async (id) => { calls.push(id); } } };
  assert.deepEqual(await M.variantC_supersedeOlder(fakeDb(t), stripe, t.subscriptions[1]), []);
  assert.deepEqual(calls, []);
});
