// R2-8 (unknown / unexpected subscriptions are flagged) and R2-9 (cancellation notices exactly once),
// payment review R2; Phase 6 WP1. Drives the REAL stripe-webhook and cancel-subscription index.ts
// (deno_function_harness.mjs). The fake database functions below emulate migration 245's
// (record_subscription_review, schedule_coaching_end, end_coaching_for_subscription); their own
// SQL behaviour -- atomicity, idempotency, ordering -- is proved by
// supabase/tests/local/payment_lifecycle_245_replay.sql.
//   node --test supabase/tests/functions/payment_lifecycle_r2_8_r2_9.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { SKIP, loadFunction, fakeDb, fakeStripeModule, fakeSupabaseModule, quietConsole } from './deno_function_harness.mjs';

const CLIENT = '11111111-1111-4111-8111-111111111111';
const COACH = '22222222-2222-4222-8222-222222222222';
const PERIOD_END = Math.floor(Date.parse('2027-01-03T00:00:00Z') / 1000);
const PRICES = {
  STRIPE_SELF_GUIDED_PRICE_ID: 'price_self', STRIPE_AI_GUIDED_PRICE_ID: 'price_ai',
  STRIPE_COACH_STARTER_PRICE_ID: 'price_starter', STRIPE_COACH_GROWTH_PRICE_ID: 'price_growth',
  STRIPE_COACH_ELITE_PRICE_ID: 'price_elite',
};

/** Fake 245 functions over the fake tables, with the SQL functions' once-only semantics. */
function fake245(tables) {
  const reviews = (tables.stripe_subscription_reviews ??= []);
  const notices = (tables.notifications ??= []);
  return {
    record_subscription_review: (a) => {
      const known = (tables.subscriptions ?? []).some((s) => s.stripe_subscription_id === a.p_subscription_id);
      if (a.p_reason === 'unknown_subscription' && known) return 'known';
      reviews.push({ ...a });
      return 'recorded';
    },
    // keyed on the NOTICE per period (WP1 review W1-1), as migration 245 now is
    schedule_coaching_end: ({ p_subscription, p_ends_at }) => {
      const s = tables.subscriptions.find((r) => r.id === p_subscription);
      if (!s) return { changed: false, notified: false };
      const changed = s.cancel_at_period_end !== true;
      s.cancel_at_period_end = true;
      if (!['coach', 'package_monthly'].includes(s.kind) || !s.coach_id) return { changed, notified: false };
      const key = p_ends_at ?? s.current_period_end ?? 'infinity';
      if (s.coaching_end_noticed_for === key) return { changed, notified: false };
      s.coaching_end_noticed_for = key;
      notices.push({ recipient_id: s.coach_id, type: 'coaching_ending' });
      return { changed, notified: true };
    },
    end_coaching_for_subscription: ({ p_subscription, p_by }) => {
      const s = tables.subscriptions.find((r) => r.id === p_subscription);
      if (!s || !['coach', 'package_monthly'].includes(s.kind) || !s.coach_id) return { ended: 0, notified: false };
      const rels = (tables.coach_client_relationships ?? []).filter((r) => r.client_id === s.user_id && r.coach_id === s.coach_id
        && (p_by === 'billing' ? r.status === 'active' : r.status !== 'cancelled'));
      for (const r of rels) { r.status = 'cancelled'; r.cancelled_by = p_by; }
      if (rels.length) notices.push({ recipient_id: s.coach_id, type: 'coaching_ended' });
      return { ended: rels.length, notified: rels.length > 0 };
    },
  };
}

// ── stripe-webhook ──────────────────────────────────────────────────────────────────────────
function webhookStripe(now = {}) {
  return {
    webhooks: { constructEventAsync: async (raw) => JSON.parse(raw) },
    subscriptions: {
      retrieve: async (id) => {
        if (!now[id]) throw Object.assign(new Error('No such subscription'), { code: 'resource_missing' });
        const prices = now[id].prices ?? [now[id].price ?? 'price_ai'];
        return { id, customer: 'cus_1', metadata: {}, items: { data: prices.map((p) => ({ price: { id: p } })) },
                 current_period_end: PERIOD_END, cancel_at_period_end: false, ...now[id] };
      },
    },
  };
}
async function deliver({ tables, stripeNow = {}, event, fail, env = PRICES }) {
  const db = fakeDb(tables, { fail, rpc: fake245(tables) });
  const handler = await loadFunction('stripe-webhook', {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(webhookStripe(stripeNow)),
    },
    env: { STRIPE_WEBHOOK_SECRET: 'whsec_fake_for_tests', ...env },
    console: quietConsole(),
  });
  const res = await handler(new Request('http://localhost/stripe-webhook', {
    method: 'POST', headers: { 'stripe-signature': 't=1,v1=fake' }, body: JSON.stringify(event),
  }));
  return { res, db };
}
const ev = (type, object, id = 'evt_1', created = 1764547200) => ({ id, type, created, data: { object } });
const calls = (db, fn) => db.log.filter((l) => l.rpc === fn);

test('R2-8: a live subscription with no local row is flagged for review (and nothing is granted)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [] };
  const { res, db } = await deliver({ tables, stripeNow: { sub_x: { status: 'active', price: 'price_ai' } },
    event: ev('customer.subscription.updated', { id: 'sub_x', status: 'active' }) });
  assert.equal(res.status, 200);
  const c = calls(db, 'record_subscription_review');
  assert.equal(c.length, 1, 'THE defect R2-8: the unknown live subscription was acknowledged with nothing flagged');
  assert.equal(c[0].args.p_reason, 'unknown_subscription');
  assert.equal(c[0].args.p_subscription_id, 'sub_x');
  assert.equal(c[0].args.p_status, 'active');
  assert.equal(c[0].args.p_event_id, 'evt_1');
  assert.equal(c[0].args.p_event_created, new Date(1764547200 * 1000).toISOString());
  assert.equal(tables.subscriptions.length, 0, 'no access row is created');
});

test('R2-8: a refused review write answers 500 so Stripe redelivers (never a silent 200)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [] };
  const { res } = await deliver({ tables, stripeNow: { sub_x: { status: 'active' } },
    event: ev('customer.subscription.updated', { id: 'sub_x', status: 'active' }),
    fail: (step) => step === 'rpc:record_subscription_review' });
  assert.equal(res.status, 500);
});

test('R2-8: a known subscription is updated and not flagged', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'ai_guided', status: 'active' }] };
  const { res, db } = await deliver({ tables, stripeNow: { sub_1: { status: 'past_due', price: 'price_ai' } },
    event: ev('customer.subscription.updated', { id: 'sub_1', status: 'active' }) });
  assert.equal(res.status, 200);
  assert.equal(tables.subscriptions[0].status, 'past_due');
  assert.equal(calls(db, 'record_subscription_review').length, 0);
});

test('R2-8: a known PLATFORM subscription on a price this deployment does not sell is flagged', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'self_guided', status: 'active' }] };
  const { res, db } = await deliver({ tables, stripeNow: { sub_1: { status: 'active', price: 'price_unsold' } },
    event: ev('customer.subscription.updated', { id: 'sub_1', status: 'active' }) });
  assert.equal(res.status, 200);
  const c = calls(db, 'record_subscription_review');
  assert.equal(c.length, 1);
  assert.equal(c[0].args.p_reason, 'unexpected_price');
  assert.equal(c[0].args.p_price_id, 'price_unsold');
  assert.equal(tables.subscriptions[0].status, 'active', 'the price review changes no access');
});

test('R2-8: a coach subscription (per-coach inline price) is not price-checked', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'coach', coach_id: COACH, status: 'active' }] };
  const { db } = await deliver({ tables, stripeNow: { sub_1: { status: 'active', price: 'price_inline_123' } },
    event: ev('customer.subscription.updated', { id: 'sub_1', status: 'active' }) });
  assert.equal(calls(db, 'record_subscription_review').length, 0);
});

test('R2-8: with no platform prices configured, prices are not judged (nothing to compare)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'self_guided', status: 'active' }] };
  const { db } = await deliver({ tables, env: {}, stripeNow: { sub_1: { status: 'active', price: 'price_whatever' } },
    event: ev('customer.subscription.updated', { id: 'sub_1', status: 'active' }) });
  assert.equal(calls(db, 'record_subscription_review').length, 0);
});

test('R2-8: a `deleted` event for an unknown subscription is handed to the review writer (it decides)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [] };
  const { res, db } = await deliver({ tables, event: ev('customer.subscription.deleted', { id: 'sub_gone', status: 'canceled', customer: 'cus_9' }) });
  assert.equal(res.status, 200);
  const c = calls(db, 'record_subscription_review');
  assert.equal(c.length, 1);
  assert.equal(c[0].args.p_status, 'canceled');
});

test('R2-9: `deleted` ends coaching through the one-transaction function, not a separate notice insert', { skip: SKIP }, async () => {
  const tables = {
    subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_A', user_id: CLIENT, kind: 'coach', coach_id: COACH, status: 'active' }],
    coach_client_relationships: [{ id: 'r1', client_id: CLIENT, coach_id: COACH, status: 'active' }],
    notifications: [],
  };
  const event = ev('customer.subscription.deleted', { id: 'sub_A', status: 'canceled', canceled_at: PERIOD_END - 10 });
  const { res, db } = await deliver({ tables, event });
  assert.equal(res.status, 200);
  const c = calls(db, 'end_coaching_for_subscription');
  assert.equal(c.length, 1, 'THE defect R2-9: the end and its notice were two writes (a failed notice was lost on redelivery)');
  assert.deepEqual(c[0].args, { p_subscription: 's1', p_by: 'billing' });
  assert.equal(tables.notifications.length, 1);
  const again = await deliver({ tables, event });
  assert.equal(again.res.status, 200);
  assert.equal(tables.notifications.length, 1, 'a redelivery tells nobody again');
});

test('R2-9: a refused end-of-coaching write answers 500 so Stripe redelivers (the notice is not lost)', { skip: SKIP }, async () => {
  const tables = {
    subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_A', user_id: CLIENT, kind: 'coach', coach_id: COACH, status: 'active' }],
    coach_client_relationships: [{ id: 'r1', client_id: CLIENT, coach_id: COACH, status: 'active' }],
    notifications: [],
  };
  const { res } = await deliver({ tables, event: ev('customer.subscription.deleted', { id: 'sub_A', status: 'canceled' }),
    fail: (step) => step === 'rpc:end_coaching_for_subscription' });
  assert.equal(res.status, 500);
});

// ── cancel-subscription ─────────────────────────────────────────────────────────────────────
function cancelStripe({ gone = false } = {}) {
  return {
    subscriptions: {
      update: async (id) => {
        if (gone) throw Object.assign(new Error('No such subscription'), { code: 'resource_missing' });
        return { id, current_period_end: PERIOD_END, cancel_at_period_end: true };
      },
      retrieve: async (id) => ({ id, status: gone ? 'canceled' : 'active' }),
      cancel: async (id) => { if (gone) throw Object.assign(new Error('gone'), { code: 'resource_missing' }); return { id, status: 'canceled' }; },
    },
  };
}
async function cancel({ tables, gone = false, fail }) {
  const db = fakeDb(tables, { fail, rpc: fake245(tables) });
  const handler = await loadFunction('cancel-subscription', {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db, { id: CLIENT }),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(cancelStripe({ gone })),
    },
    env: {},
    console: quietConsole(),
  });
  const res = await handler(new Request('http://localhost/cancel-subscription', {
    method: 'POST', headers: { Authorization: 'Bearer x' }, body: JSON.stringify({ subscriptionId: 's1' }),
  }));
  return { res, db };
}
const coachTables = () => ({
  subscriptions: [{ id: 's1', user_id: CLIENT, kind: 'coach', coach_id: COACH, stripe_subscription_id: 'sub_A', status: 'active', cancel_at_period_end: false }],
  coach_client_relationships: [{ id: 'r1', client_id: CLIENT, coach_id: COACH, status: 'active' }],
  user_profiles: [{ id: CLIENT, first_name: 'Pat', last_name: 'Client' }],
  notifications: [],
});

test('R2-9: cancelling coaching twice (retry, double tap) tells the coach ONCE', { skip: SKIP }, async () => {
  const tables = coachTables();
  const a = await cancel({ tables });
  const b = await cancel({ tables });
  assert.equal(a.res.status, 200);
  assert.equal(b.res.status, 200);
  assert.equal(tables.notifications.filter((n) => n.type === 'coaching_ending').length, 1,
    'THE defect R2-9: every call inserted "A client is ending coaching" again');
  assert.equal(calls(a.db, 'schedule_coaching_end').length, 1);
});

test('R2-9: a refused schedule write answers 500 (the retry will set the flag AND send the notice)', { skip: SKIP }, async () => {
  const tables = coachTables();
  const { res } = await cancel({ tables, fail: (step) => step === 'rpc:schedule_coaching_end' });
  assert.equal(res.status, 500);
});

test('R2-9: the immediate path (Stripe already gone) ends coaching once and tells the coach once', { skip: SKIP }, async () => {
  const tables = coachTables();
  const a = await cancel({ tables, gone: true });
  const b = await cancel({ tables, gone: true });
  assert.equal(a.res.status, 200);
  assert.equal(b.res.status, 200);
  assert.equal(tables.coach_client_relationships[0].status, 'cancelled');
  assert.equal(tables.notifications.filter((n) => n.type === 'coaching_ended').length, 1,
    'THE defect R2-9: a retry inserted "A client ended coaching" again');
  assert.deepEqual(calls(a.db, 'end_coaching_for_subscription')[0].args, { p_subscription: 's1', p_by: 'client' });
});

test('R2-9: on the immediate path a refused end-of-coaching write answers 500', { skip: SKIP }, async () => {
  const tables = coachTables();
  const { res } = await cancel({ tables, gone: true, fail: (step) => step === 'rpc:end_coaching_for_subscription' });
  assert.equal(res.status, 500);
});

// ── WP1 independent review (W1-1, W1-3, W1-4) ───────────────────────────────────────────────
test('W1-3: a subscription CREATED live with no local row (e.g. in the Stripe dashboard) is flagged', { skip: SKIP }, async () => {
  const tables = { subscriptions: [] };
  const { res, db } = await deliver({ tables, stripeNow: { sub_new: { status: 'active' } },
    event: ev('customer.subscription.created', { id: 'sub_new', status: 'active' }) });
  assert.equal(res.status, 200);
  const c = calls(db, 'record_subscription_review');
  assert.equal(c.length, 1, 'THE gap W1-3: created events were acknowledged with nothing recorded');
  assert.equal(c[0].args.p_reason, 'unknown_subscription');
  assert.equal(c[0].args.p_event_type, 'customer.subscription.created');
});

test('W1-1: a period-end cancel reported by the webhook (cancel-subscription or Billing Portal) tells the coach once', { skip: SKIP }, async () => {
  const tables = {
    subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_A', user_id: CLIENT, kind: 'coach', coach_id: COACH, status: 'active', cancel_at_period_end: false }],
    notifications: [],
  };
  const event = ev('customer.subscription.updated', { id: 'sub_A', status: 'active' });
  const { res, db } = await deliver({ tables, stripeNow: { sub_A: { status: 'active', cancel_at_period_end: true } }, event });
  assert.equal(res.status, 200);
  const c = calls(db, 'schedule_coaching_end');
  assert.equal(c.length, 1, 'THE defect W1-1: the webhook set the flag and nobody told the coach');
  assert.deepEqual(c[0].args, { p_subscription: 's1', p_ends_at: new Date(PERIOD_END * 1000).toISOString() });
  assert.equal(tables.notifications.filter((n) => n.type === 'coaching_ending').length, 1);
  await deliver({ tables, stripeNow: { sub_A: { status: 'active', cancel_at_period_end: true } }, event: ev('customer.subscription.updated', { id: 'sub_A' }, 'evt_2') });
  assert.equal(tables.notifications.filter((n) => n.type === 'coaching_ending').length, 1, 'a second report tells nobody again');
});

test('W1-1: the webhook first, cancel-subscription second (or a retry after a failure): still exactly one notice', { skip: SKIP }, async () => {
  const tables = coachTables();
  tables.subscriptions[0].current_period_end = new Date(PERIOD_END * 1000).toISOString();
  await deliver({ tables, stripeNow: { sub_A: { status: 'active', cancel_at_period_end: true } },
    event: ev('customer.subscription.updated', { id: 'sub_A' }) });
  const a = await cancel({ tables });
  assert.equal(a.res.status, 200);
  assert.equal(tables.notifications.filter((n) => n.type === 'coaching_ending').length, 1);
});

test('W1-1: a refused schedule write from the webhook answers 500 (Stripe redelivers; the notice is not lost)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_A', user_id: CLIENT, kind: 'coach', coach_id: COACH, status: 'active' }], notifications: [] };
  const { res } = await deliver({ tables, stripeNow: { sub_A: { status: 'active', cancel_at_period_end: true } },
    event: ev('customer.subscription.updated', { id: 'sub_A' }), fail: (step) => step === 'rpc:schedule_coaching_end' });
  assert.equal(res.status, 500);
});

test('W1-4: a platform subscription on ANOTHER plan\'s sold price is flagged (ai_guided paying the self_guided price)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'ai_guided', status: 'active' }] };
  const { db } = await deliver({ tables, stripeNow: { sub_1: { status: 'active', price: 'price_self' } },
    event: ev('customer.subscription.updated', { id: 'sub_1' }) });
  const c = calls(db, 'record_subscription_review');
  assert.equal(c.length, 1, 'THE gap W1-4: any sold price passed, whatever the plan');
  assert.equal(c[0].args.p_reason, 'unexpected_price');
});

test('W1-4: a coach plan is checked against ITS tier\'s price', { skip: SKIP }, async () => {
  const row = { id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'coach_plan', plan_tier: 'growth', status: 'active' };
  const wrong = await deliver({ tables: { subscriptions: [{ ...row }] }, stripeNow: { sub_1: { status: 'active', price: 'price_starter' } },
    event: ev('customer.subscription.updated', { id: 'sub_1' }) });
  assert.equal(calls(wrong.db, 'record_subscription_review').length, 1, 'growth tier on the starter price');
  const right = await deliver({ tables: { subscriptions: [{ ...row }] }, stripeNow: { sub_1: { status: 'active', price: 'price_growth' } },
    event: ev('customer.subscription.updated', { id: 'sub_1' }) });
  assert.equal(calls(right.db, 'record_subscription_review').length, 0);
});

test('W1-4: every item is checked (a second item on an unsold price is flagged)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 's1', stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'ai_guided', status: 'active' }] };
  const { db } = await deliver({ tables, stripeNow: { sub_1: { status: 'active', prices: ['price_ai', 'price_unsold'] } },
    event: ev('customer.subscription.updated', { id: 'sub_1' }) });
  const c = calls(db, 'record_subscription_review');
  assert.equal(c.length, 1);
  assert.equal(c[0].args.p_price_id, 'price_unsold');
});

// ── WP2 methodology review MR-1: payment OWNERSHIP, behaviourally (not by source text) ───────
const OTHER = '33333333-3333-4333-8333-333333333333';
function countingStripe() {
  const calls = [];
  const rec = (name, ret) => async (...a) => { calls.push([name, ...a]); return ret(...a); };
  return {
    calls,
    subscriptions: {
      update: rec('update', (id) => ({ id, status: 'active', current_period_end: PERIOD_END, cancel_at_period_end: true })),
      retrieve: rec('retrieve', (id) => ({ id, status: 'active', items: { data: [{ id: 'si_1', price: { id: 'price_ai' } }] } })),
      cancel: rec('cancel', (id) => ({ id, status: 'canceled' })),
    },
  };
}
async function callAs(fnName, userId, body, tables) {
  const db = fakeDb(tables, { rpc: fake245(tables) });
  const stripe = countingStripe();
  const handler = await loadFunction(fnName, {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db, { id: userId }),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(stripe),
    },
    env: { STRIPE_SELF_GUIDED_PRICE_ID: 'price_self', STRIPE_AI_GUIDED_PRICE_ID: 'price_ai' },
    console: quietConsole(),
  });
  const res = await handler(new Request(`http://localhost/${fnName}`, {
    method: 'POST', headers: { Authorization: 'Bearer x' }, body: JSON.stringify(body),
  }));
  return { res, db, stripe };
}

test('MR-1: a member cannot cancel ANOTHER member\'s subscription (403; no Stripe call; nothing written)', { skip: SKIP }, async () => {
  const tables = coachTables();                       // s1 belongs to CLIENT
  const { res, db, stripe } = await callAs('cancel-subscription', OTHER, { subscriptionId: 's1' }, tables);
  assert.equal(res.status, 403);
  assert.deepEqual(stripe.calls, [], 'Stripe was never asked to change someone else\'s subscription');
  assert.equal(db.log.filter((l) => l.rpc).length, 0, 'no state-changing function was called');
  assert.equal(tables.subscriptions[0].cancel_at_period_end, false);
  assert.equal(tables.coach_client_relationships[0].status, 'active');
  assert.equal(tables.notifications.length, 0);
});

test('MR-1: the owner\'s own cancellation still works (positive control)', { skip: SKIP }, async () => {
  const tables = coachTables();
  const { res, stripe } = await callAs('cancel-subscription', CLIENT, { subscriptionId: 's1' }, tables);
  assert.equal(res.status, 200);
  assert.ok(stripe.calls.some((c) => c[0] === 'update'));
});

test('MR-1: update-subscription changes only the CALLER\'s membership (another member\'s is never touched)', { skip: SKIP }, async () => {
  const tables = { subscriptions: [{ id: 'sX', user_id: OTHER, kind: 'ai_guided', status: 'active', stripe_subscription_id: 'sub_X' }] };
  const { res, stripe } = await callAs('update-subscription', CLIENT, { newKind: 'self_guided' }, tables);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { needsCheckout: true }, 'the caller has no membership of its own');
  assert.deepEqual(stripe.calls, [], 'no Stripe call on someone else\'s subscription');
  assert.equal(tables.subscriptions[0].kind, 'ai_guided');
});
