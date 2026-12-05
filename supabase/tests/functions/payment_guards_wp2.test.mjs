// Payment guards pinned BEHAVIOURALLY (Phase 6 WP2, methodology review MR-1 / MR-2): until now the
// webhook's signature refusal and create-checkout's own-coaching / duplicate checks were pinned only on
// source text. These drive the REAL index.ts (deno_function_harness.mjs) and assert what happens.
//   node --test supabase/tests/functions/payment_guards_wp2.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { SKIP, loadFunction, fakeDb, fakeStripeModule, fakeSupabaseModule, quietConsole } from './deno_function_harness.mjs';

const USER = { id: '11111111-1111-4111-8111-111111111111', email: 'm@example.test' };
const COACH = '22222222-2222-4222-8222-222222222222';

// ── stripe-webhook: nothing is read or written unless Stripe's signature verifies ────────────
async function webhook({ sig = 't=1,v1=x', verify = 'ok', env = { STRIPE_WEBHOOK_SECRET: 'whsec_fake_for_tests' } } = {}) {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: USER.id, kind: 'ai_guided', status: 'active' }] };
  const db = fakeDb(tables, { rpc: { end_coaching_for_subscription: () => ({ ended: 0, notified: false }), record_subscription_review: () => 'known' } });
  const stripe = {
    webhooks: { constructEventAsync: async (raw) => { if (verify !== 'ok') throw new Error('No signatures found'); return JSON.parse(raw); } },
    subscriptions: { retrieve: async (id) => ({ id, status: 'canceled', items: { data: [] } }) },
  };
  const handler = await loadFunction('stripe-webhook', {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(stripe),
    },
    env, console: quietConsole(),
  });
  const headers = sig ? { 'stripe-signature': sig } : {};
  const event = { id: 'evt_forged', type: 'customer.subscription.deleted', data: { object: { id: 'sub_1', status: 'canceled' } } };
  const res = await handler(new Request('http://localhost/stripe-webhook', { method: 'POST', headers, body: JSON.stringify(event) }));
  return { res, db, tables };
}

test('webhook: no stripe-signature header -> 400 and nothing read or written', { skip: SKIP }, async () => {
  const { res, db, tables } = await webhook({ sig: null });
  assert.equal(res.status, 400);
  assert.equal(db.log.length, 0, 'the database was touched by an unsigned request');
  assert.equal(tables.subscriptions[0].status, 'active');
});

test('webhook: a signature that does not verify -> 400 and nothing read or written', { skip: SKIP }, async () => {
  const { res, db, tables } = await webhook({ verify: 'bad' });
  assert.equal(res.status, 400);
  assert.equal(db.log.length, 0, 'a forged event reached the database');
  assert.equal(tables.subscriptions[0].status, 'active');
});

test('webhook: no signing secret configured -> 500 and nothing processed (R2-F11e)', { skip: SKIP }, async () => {
  const { res, db } = await webhook({ env: {} });
  assert.equal(res.status, 500);
  assert.equal(db.log.length, 0);
});

test('webhook: a verified event is processed (positive control)', { skip: SKIP }, async () => {
  const { res, tables } = await webhook({});
  assert.equal(res.status, 200);
  assert.equal(tables.subscriptions[0].status, 'canceled');
});

// ── create-checkout: no Stripe session for one's own coaching, or a second live subscription ───
async function checkout(body, tables) {
  const db = fakeDb(tables, { rpc: { event_seats_left: () => null } });
  const seen = { sessions: 0 };
  const stripe = {
    customers: { create: async () => ({ id: 'cus_new' }) },
    checkout: { sessions: { create: async () => { seen.sessions++; return { id: 'cs_1', url: 'https://checkout.stripe.com/c/1' }; } } },
  };
  const handler = await loadFunction('create-checkout', {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db, USER),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(stripe),
    },
    env: { STRIPE_AI_GUIDED_PRICE_ID: 'price_ai', APP_URL: 'https://12circle.app' },
    console: quietConsole(),
  });
  const res = await handler(new Request('http://localhost/create-checkout', {
    method: 'POST', headers: { Authorization: 'Bearer x' }, body: JSON.stringify(body),
  }));
  return { res, seen };
}
const base = () => ({ subscriptions: [], stripe_checkout_ledger: [], user_profiles: [{ id: USER.id, stripe_customer_id: 'cus_1' }],
  coach_client_relationships: [], coach_profiles: [] });

test('create-checkout: a coach cannot buy its OWN coaching (400, no Stripe session) (R2-F10)', { skip: SKIP }, async () => {
  // Phase 6 WP2 (mutant J30 survived): the caller is a fully set-up coach -- priced, Connect enabled -- so
  // without the guard a session WOULD open; the refusal must be the own-coaching one, not "no price".
  const t = base();
  Object.assign(t.user_profiles[0], { role: 'coach', pricing_monthly: 80, first_name: 'Self', last_name: 'Coach',
    stripe_account_id: 'acct_self', stripe_charges_enabled: true });
  const { res, seen } = await checkout({ kind: 'coach', coachId: USER.id }, t);
  assert.equal(res.status, 400);
  assert.equal((await res.json()).error, 'You cannot subscribe to your own coaching.');
  assert.equal(seen.sessions, 0);
});

test('create-checkout: a second live membership is refused (already_subscribed, no Stripe session)', { skip: SKIP }, async () => {
  const t = base();
  t.subscriptions.push({ id: 's0', user_id: USER.id, kind: 'ai_guided', status: 'active' });
  const { res, seen } = await checkout({ kind: 'ai_guided' }, t);
  assert.notEqual(res.status, 200);
  assert.equal((await res.json()).code, 'already_subscribed');
  assert.equal(seen.sessions, 0);
});

test('create-checkout: a first membership opens one Stripe session (positive control)', { skip: SKIP }, async () => {
  const { res, seen } = await checkout({ kind: 'ai_guided' }, base());
  assert.equal(res.status, 200);
  assert.equal(seen.sessions, 1);
});
