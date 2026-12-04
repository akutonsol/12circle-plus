// stripe-webhook: customer.subscription.updated / .deleted, run against the REAL index.ts
// (deno_function_harness.mjs) with a fake Stripe and an in-memory database.
//   node --test supabase/tests/functions/stripe_webhook_subscription_events.test.mjs
//
// Phase 5 (independent review R2, R2-10): K-23 and the deleted handler's coach filter were pinned
// only on source text (mutants J13 and J30 survived); these drive the handler and assert what the
// rows end as.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { SKIP, loadFunction, fakeDb, fakeStripeModule, fakeSupabaseModule, quietConsole } from './deno_function_harness.mjs';

const CLIENT = '11111111-1111-4111-8111-111111111111';
const COACH_A = '22222222-2222-4222-8222-222222222222';
const COACH_B = '33333333-3333-4333-8333-333333333333';
const PERIOD_END = Math.floor(Date.parse('2027-01-03T00:00:00Z') / 1000);

/** Stripe as it holds each subscription NOW (the `updated` handler re-reads it). */
function fakeStripe(now = {}) {
  const calls = [];
  return {
    calls,
    webhooks: { constructEventAsync: async (raw) => JSON.parse(raw) },
    subscriptions: {
      retrieve: async (id) => {
        calls.push(['retrieve', id]);
        if (!now[id]) throw Object.assign(new Error('No such subscription'), { code: 'resource_missing' });
        return { id, items: { data: [{ price: { id: 'price_1' } }] }, current_period_end: PERIOD_END, cancel_at_period_end: false, ...now[id] };
      },
    },
  };
}

// Phase 6 (migration 245): the webhook now calls record_subscription_review (R2-8) and
// end_coaching_for_subscription (R2-9). These emulate the SQL functions' semantics on the fake tables
// (the SQL itself is proved by supabase/tests/local/payment_lifecycle_245_replay.sql). The
// assertions below are unchanged.
function fake245(tables) {
  return {
    record_subscription_review: (a) =>
      (tables.subscriptions ?? []).some((s) => s.stripe_subscription_id === a.p_subscription_id) ? 'known' : 'recorded',
    end_coaching_for_subscription: ({ p_subscription, p_by }) => {
      const s = (tables.subscriptions ?? []).find((r) => r.id === p_subscription);
      if (!s || !['coach', 'package_monthly'].includes(s.kind) || !s.coach_id) return { ended: 0, notified: false };
      const rels = (tables.coach_client_relationships ?? []).filter((r) => r.client_id === s.user_id
        && r.coach_id === s.coach_id && (p_by === 'billing' ? r.status === 'active' : r.status !== 'cancelled'));
      for (const r of rels) { r.status = 'cancelled'; r.cancelled_by = p_by; }
      if (rels.length) (tables.notifications ??= []).push({ recipient_id: s.coach_id, type: 'coaching_ended' });
      return { ended: rels.length, notified: rels.length > 0 };
    },
  };
}

async function deliver({ tables, stripeNow = {}, event, fail, rpc }) {
  const db = fakeDb(tables, { fail, rpc: rpc ?? fake245(tables) });
  const stripe = fakeStripe(stripeNow);
  const con = quietConsole();
  const handler = await loadFunction('stripe-webhook', {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(stripe),
    },
    env: { STRIPE_WEBHOOK_SECRET: 'whsec_fake_for_tests' },
    console: con,
  });
  const res = await handler(new Request('http://localhost/stripe-webhook', {
    method: 'POST', headers: { 'stripe-signature': 't=1,v1=fake' }, body: JSON.stringify(event),
  }));
  return { res, db, stripe, con };
}

const subEvent = (type, object, id = 'evt_1') => ({ id, type, data: { object } });

test('K-23: a late `updated` event cannot un-cancel a canceled subscription', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'self_guided', status: 'canceled' }] };
  const { res } = await deliver({
    tables,
    stripeNow: { sub_1: { status: 'active' } },   // whatever Stripe answers, canceled is terminal here
    event: subEvent('customer.subscription.updated', { id: 'sub_1', status: 'active' }),
  });
  assert.equal(res.status, 200);
  assert.equal(tables.subscriptions[0].status, 'canceled', 'THE defect K-23: the stale live status restored access');
});

test('K-23 (positive): an `updated` event writes the current state onto a live row', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'self_guided', status: 'active' }] };
  const { res } = await deliver({
    tables,
    stripeNow: { sub_1: { status: 'past_due', cancel_at_period_end: true } },
    event: subEvent('customer.subscription.updated', { id: 'sub_1', status: 'active' }),
  });
  assert.equal(res.status, 200);
  assert.equal(tables.subscriptions[0].status, 'past_due');
  assert.equal(tables.subscriptions[0].cancel_at_period_end, true);
});

test('J30: `deleted` ends the relationship with THAT subscription\'s coach only, and tells that coach once', { skip: SKIP }, async () => {
  const tables = {
    subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_A', user_id: CLIENT, kind: 'coach', coach_id: COACH_A, status: 'active' }],
    coach_client_relationships: [
      { id: 'rA', client_id: CLIENT, coach_id: COACH_A, status: 'active' },
      { id: 'rB', client_id: CLIENT, coach_id: COACH_B, status: 'active' },
    ],
    notifications: [],
  };
  const event = subEvent('customer.subscription.deleted', { id: 'sub_A', status: 'canceled', canceled_at: PERIOD_END - 10 });
  const { res } = await deliver({ tables, event });
  assert.equal(res.status, 200);
  const rel = Object.fromEntries(tables.coach_client_relationships.map((r) => [r.coach_id, r.status]));
  assert.equal(rel[COACH_A], 'cancelled');
  assert.equal(rel[COACH_B], 'active', 'THE defect J30: the client\'s other coaching ended with this subscription');
  assert.equal(tables.subscriptions[0].status, 'canceled');
  assert.deepEqual(tables.notifications.map((n) => [n.recipient_id, n.type]), [[COACH_A, 'coaching_ended']]);
  // redelivered: nothing more ends and nobody is told again
  const again = await deliver({ tables, event });
  assert.equal(again.res.status, 200);
  assert.equal(tables.notifications.length, 1);
  assert.equal(tables.coach_client_relationships.find((r) => r.coach_id === COACH_B).status, 'active');
});

test('`deleted` for a platform membership ends no coaching relationship', { skip: SKIP }, async () => {
  const tables = {
    subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_M', user_id: CLIENT, kind: 'ai_guided', coach_id: null, status: 'active' }],
    coach_client_relationships: [{ id: 'rA', client_id: CLIENT, coach_id: COACH_A, status: 'active' }],
    notifications: [],
  };
  const { res } = await deliver({ tables, event: subEvent('customer.subscription.deleted', { id: 'sub_M', status: 'canceled' }) });
  assert.equal(res.status, 200);
  assert.equal(tables.coach_client_relationships[0].status, 'active');
  assert.equal(tables.notifications.length, 0);
});
