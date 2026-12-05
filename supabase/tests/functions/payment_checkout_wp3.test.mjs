// Phase 6 WP3 review fixes in create-checkout, pinned BEHAVIOURALLY on the real index.ts
// (deno_function_harness.mjs): WP3-A12 commission rate validation and Stripe's two-decimal percent,
// WP3-A13 a coach price that rounds to 0 cents, WP3-A14 an event whose is_free is NULL, WP3-A16
// own-key map lookups and generic error bodies.
//   node --test supabase/tests/functions/payment_checkout_wp3.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { SKIP, loadFunction, fakeDb, fakeStripeModule, fakeSupabaseModule, quietConsole } from './deno_function_harness.mjs';

const USER = { id: '11111111-1111-4111-8111-111111111111', email: 'm@example.test' };
const COACH = '22222222-2222-4222-8222-222222222222';
const EVENT = '33333333-3333-4333-8333-333333333333';

async function checkout(body, tables, { sessionsCreate } = {}) {
  const db = fakeDb(tables, { rpc: { event_seats_left: () => null } });   // no seat limit
  const seen = { sessions: [] };
  const stripe = {
    customers: { create: async () => ({ id: 'cus_new' }) },
    checkout: { sessions: { create: sessionsCreate ?? (async (args) => { seen.sessions.push(args); return { id: 'cs_1', url: 'https://checkout.stripe.com/c/1' }; }) } },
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
  let json = null; try { json = await res.json(); } catch { /* not json */ }
  return { res, json, seen };
}

const base = () => ({
  subscriptions: [], stripe_checkout_ledger: [], payments: [], coach_packages: [], events: [], event_registrations: [],
  platform_settings: [],
  user_profiles: [
    { id: USER.id, stripe_customer_id: 'cus_1' },
    { id: COACH, role: 'coach', pricing_monthly: 100, first_name: 'Co', last_name: 'Ach',
      stripe_account_id: 'acct_coach', stripe_charges_enabled: true, marketplace_commission_rate: null },
  ],
  coach_client_relationships: [{ client_id: USER.id, coach_id: COACH, status: 'pending', client_source: 'marketplace', monthly_price: null }],
  coach_profiles: [],
});

// ── WP3-A12 ────────────────────────────────────────────────────────────────────────────────
test('A12: a configured 12.5% rate is passed to Stripe as 12.5 (it was rounded to 13)', { skip: SKIP }, async () => {
  const t = base(); t.platform_settings.push({ key: 'marketplace_commission_rate', value: '0.1250' });
  const { res, seen } = await checkout({ kind: 'coach', coachId: COACH }, t);
  assert.equal(res.status, 200);
  assert.equal(seen.sessions.length, 1);
  assert.equal(seen.sessions[0].subscription_data.application_fee_percent, 12.5);
  assert.equal(seen.sessions[0].metadata.commission_rate, '0.125');
});

for (const bad of ['-0.0500', '1.5000', 'ten percent']) {
  test(`A12: an out-of-range stored rate (${bad}) is ignored -> the 10% default, never a dropped or >100% fee`, { skip: SKIP }, async () => {
    const t = base(); t.platform_settings.push({ key: 'marketplace_commission_rate', value: bad });
    const { res, seen } = await checkout({ kind: 'coach', coachId: COACH }, t);
    assert.equal(res.status, 200);
    assert.equal(seen.sessions[0].subscription_data.application_fee_percent, 10);
    assert.equal(seen.sessions[0].metadata.commission_rate, '0.1');
  });
}

// ── WP3-A13 ────────────────────────────────────────────────────────────────────────────────
test('A13: a coach price that rounds to 0 cents opens no session (it opened a $0 PLATFORM subscription)', { skip: SKIP }, async () => {
  const t = base(); t.user_profiles[1].pricing_monthly = 0.004;
  const { res, json, seen } = await checkout({ kind: 'coach', coachId: COACH }, t);
  assert.equal(res.status, 400);
  assert.equal(json.error, 'Coach has no price set');
  assert.equal(seen.sessions.length, 0);
});

test('A13 control: a real coach price is charged on the coach\'s Connect account', { skip: SKIP }, async () => {
  const { res, seen } = await checkout({ kind: 'coach', coachId: COACH }, base());
  assert.equal(res.status, 200);
  assert.equal(seen.sessions[0].subscription_data.transfer_data.destination, 'acct_coach');
});

// ── WP3-A14 ────────────────────────────────────────────────────────────────────────────────
test('A14: an event with is_free NULL is FREE (as for the app and 214): no charge', { skip: SKIP }, async () => {
  const t = base(); t.events.push({ id: EVENT, title: 'Run', price: 20, is_free: null, capacity: null });
  const { res, json, seen } = await checkout({ kind: 'event_ticket', eventId: EVENT }, t);
  assert.equal(res.status, 400);
  assert.match(json.error, /free/i);
  assert.equal(seen.sessions.length, 0);
});

test('A14 control: an event with is_free false and a price is charged', { skip: SKIP }, async () => {
  const t = base(); t.events.push({ id: EVENT, title: 'Run', price: 20, is_free: false, capacity: null });
  const { res, seen } = await checkout({ kind: 'event_ticket', eventId: EVENT }, t);
  assert.equal(res.status, 200);
  assert.equal(seen.sessions.length, 1);
});

// ── WP3-A16 ────────────────────────────────────────────────────────────────────────────────
for (const kind of ['__proto__', 'constructor', 'toString']) {
  test(`A16: kind "${kind}" is an unknown kind (400), not an Object.prototype hit`, { skip: SKIP }, async () => {
    const { res, json, seen } = await checkout({ kind }, base());
    assert.equal(res.status, 400);
    assert.equal(json.error, 'Unknown kind');
    assert.equal(seen.sessions.length, 0);
  });
}

test('A16: a Stripe failure returns a generic message, never the raw exception text', { skip: SKIP }, async () => {
  const { res, json } = await checkout({ kind: 'ai_guided' }, base(), {
    sessionsCreate: async () => { throw new Error('StripeAuthenticationError: Invalid API Key provided: sk_test_SECRETDETAIL'); },
  });
  assert.equal(res.status, 500);
  assert.ok(!JSON.stringify(json).includes('SECRETDETAIL'), 'the raw exception reached the caller');
  assert.ok(!JSON.stringify(json).includes('Stripe'), 'the raw exception reached the caller');
});

// ── WP3-A16 / RR4-5: every payment function's catch-all answers a generic body ─────────────────
// The signed-in client's auth call throws an exception carrying a secret-looking detail; whatever the
// function was doing, the caller must not see that text.
const throwingSupabase = {
  createClient() {
    const boom = async () => { throw new Error('PGRST internal: SECRETDETAIL sk_test_leak'); };
    const q = new Proxy({}, { get: () => () => q, apply: boom });
    return { auth: { getUser: boom }, from: () => { throw new Error('SECRETDETAIL from()'); }, rpc: boom };
  },
};
for (const fn of ['cancel-subscription', 'update-subscription', 'create-portal-session', 'stripe-connect', 'create-checkout']) {
  test(`A16: ${fn} never returns raw exception text`, { skip: SKIP }, async () => {
    const stripe = new Proxy({}, { get: () => new Proxy({}, { get: () => async () => { throw new Error('SECRETDETAIL stripe'); } }) });
    const handler = await loadFunction(fn, {
      remote: {
        'https://esm.sh/@supabase/supabase-js@2': throwingSupabase,
        'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(stripe),
      },
      env: { APP_URL: 'https://12circle.app', STRIPE_SECRET_KEY: 'sk_test_fake', STRIPE_AI_GUIDED_PRICE_ID: 'price_ai',
             STRIPE_SELF_GUIDED_PRICE_ID: 'price_self' },
      console: quietConsole(),
    });
    const res = await handler(new Request(`http://localhost/${fn}`, {
      method: 'POST', headers: { Authorization: 'Bearer x', 'Content-Type': 'application/json' },
      body: JSON.stringify({ kind: 'ai_guided', newKind: 'self_guided', subscriptionId: 's1' }),
    }));
    const text = await res.text();
    assert.ok(res.status >= 400, `status ${res.status}`);
    assert.ok(!/SECRETDETAIL|sk_test_leak|PGRST/.test(text), `raw exception text reached the caller: ${text.slice(0, 120)}`);
  });
}
