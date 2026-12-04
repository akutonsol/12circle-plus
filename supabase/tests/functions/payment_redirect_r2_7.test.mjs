// R2-7 (payment review R2; Phase 6 WP1): a payment, portal or Connect return URL chosen by the
// client must never send the member to a destination this deployment did not approve.
//   node --test supabase/tests/functions/payment_redirect_r2_7.test.mjs
//
// 1. Unit tests of supabase/functions/redirect_guard.mjs (the one validator).
// 2. Behaviour: the REAL create-checkout, create-portal-session and stripe-connect (index.ts run
//    under deno_function_harness.mjs) with a fake Stripe that records the URL it is given.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';
import { FN, SKIP, loadFunction, fakeDb, fakeStripeModule, fakeSupabaseModule, quietConsole } from './deno_function_harness.mjs';

const GUARD = resolve(FN, 'redirect_guard.mjs');
const guard = existsSync(GUARD) ? await import(GUARD) : null;
const NO_GUARD = guard ? false : 'supabase/functions/redirect_guard.mjs does not exist yet (R2-7 not fixed)';

const APP = 'https://12circle.app';
const FALLBACK = 'https://12circle.app/payment-success';

// ── 1 · the validator ───────────────────────────────────────────────────────────────────────
test('allowedOrigins: APP_URL origin (a path is ignored) plus the configured extra origins', { skip: NO_GUARD }, () => {
  const o = guard.allowedOrigins({ appUrl: 'https://12circle.app/some/path', extra: 'https://web.12circle.app, http://localhost:62130 ,not a url,https://bad/path?q' });
  assert.deepEqual([...o].sort(), ['http://localhost:62130', 'https://12circle.app', 'https://web.12circle.app']);
});

test('allowedOrigins: no APP_URL falls back to the domain the functions already use', { skip: NO_GUARD }, () => {
  assert.deepEqual([...guard.allowedOrigins({})], [APP]);
});

test('allowedOrigins: a non-https APP_URL other than loopback is not trusted', { skip: NO_GUARD }, () => {
  assert.deepEqual([...guard.allowedOrigins({ appUrl: 'http://12circle.app' })], [APP]);
  assert.deepEqual([...guard.allowedOrigins({ appUrl: 'javascript:alert(1)' })], [APP]);
});

const origins = () => guard.allowedOrigins({ appUrl: APP, extra: 'https://web.12circle.app' });

const ACCEPTED = [
  'https://12circle.app/payment-success',
  'https://12circle.app/#/payment-success',
  'https://12circle.app/checkout_complete.html?session_id={CHECKOUT_SESSION_ID}',
  'https://12circle.app/a/b?x=1&y=%2F%2Fevil.com#frag',
  'https://web.12circle.app/#/subscription',
  'https://12circle.app',
];
for (const url of ACCEPTED) {
  test(`accepted unchanged: ${url}`, { skip: NO_GUARD }, () => {
    assert.equal(guard.safeRedirect(url, FALLBACK, origins()), url);
  });
}

const REFUSED = {
  'external host': 'https://evil.example/phish',
  'lookalike suffix': 'https://12circle.app.evil.com/x',
  'unapproved subdomain': 'https://evil.12circle.app/x',
  'parent of approved subdomain is not implied': 'https://12circle.app.web/x',
  'userinfo before host': 'https://12circle.app@evil.com/x',
  'userinfo on approved host': 'https://user:pw@12circle.app/x',
  'backslash host confusion': 'https://12circle.app\\@evil.com/x',
  'backslash path start': 'https:\\\\evil.com/x',
  'protocol-relative': '//evil.com/x',
  'relative path (embedded mobile sends this)': '/checkout_complete.html',
  'scheme downgrade': 'http://12circle.app/x',
  'javascript scheme': 'javascript:alert(document.cookie)',
  'data scheme': 'data:text/html,<script>alert(1)</script>',
  'other scheme': 'ftp://12circle.app/x',
  'explicit port': 'https://12circle.app:8443/x',
  'trailing-dot host': 'https://12circle.app./x',
  'upper-case host (not normalised, refused)': 'HTTPS://12CIRCLE.APP/x',
  'percent-encoded dot in host': 'https://12circle%2eapp/x',
  'percent-encoded slashes after scheme': 'https:%2F%2Fevil.com/x',
  'unicode lookalike host': 'https://12circle.аpp/x',
  'leading whitespace': ' https://12circle.app/x',
  'embedded newline': 'https://12circle.app/x\r\nLocation: https://evil.com',
  'tab inside': 'https://12circle.app/\tx',
  'null byte': 'https://12circle.app/x\u0000',
  'empty string': '',
  'only spaces': '   ',
  'not a string': 42,
  'too long': 'https://12circle.app/' + 'a'.repeat(3000),
};
for (const [why, url] of Object.entries(REFUSED)) {
  test(`refused -> server default: ${why}`, { skip: NO_GUARD }, () => {
    assert.equal(guard.safeRedirect(url, FALLBACK, origins()), FALLBACK);
  });
}

test('missing (undefined / null) -> server default', { skip: NO_GUARD }, () => {
  assert.equal(guard.safeRedirect(undefined, FALLBACK, origins()), FALLBACK);
  assert.equal(guard.safeRedirect(null, FALLBACK, origins()), FALLBACK);
});

// ── 2 · behaviour of the real functions ─────────────────────────────────────────────────────
const USER = { id: '11111111-1111-4111-8111-111111111111', email: 'm@example.test' };

function stripeRecorder() {
  const seen = {};
  return {
    seen,
    customers: { create: async () => ({ id: 'cus_new' }) },
    checkout: { sessions: { create: async (p) => { seen.checkout = p; return { id: 'cs_1', url: 'https://checkout.stripe.com/c/1', client_secret: 'sec' }; } } },
    billingPortal: { sessions: { create: async (p) => { seen.portal = p; return { url: 'https://billing.stripe.com/p/1' }; } } },
    accountLinks: { create: async (p) => { seen.link = p; return { url: 'https://connect.stripe.com/l/1' }; } },
    accounts: { create: async () => ({ id: 'acct_1' }), retrieve: async () => ({ id: 'acct_1', details_submitted: false, charges_enabled: false, payouts_enabled: false }) },
  };
}

async function call(name, body, { env = {}, tables } = {}) {
  const db = fakeDb(tables ?? {
    subscriptions: [], stripe_checkout_ledger: [],
    user_profiles: [{ id: USER.id, stripe_customer_id: 'cus_1', stripe_account_id: 'acct_1', role: 'coach' }],
    coach_profiles: [{ id: USER.id, stripe_account_id: 'acct_1' }],
  });
  const stripe = stripeRecorder();
  const handler = await loadFunction(name, {
    remote: {
      'https://esm.sh/@supabase/supabase-js@2': fakeSupabaseModule(db, USER),
      'https://esm.sh/stripe@16.12.0?target=deno': fakeStripeModule(stripe),
    },
    env: { STRIPE_SECRET_KEY: 'sk_test_fake_for_tests', STRIPE_AI_GUIDED_PRICE_ID: 'price_ai', APP_URL: APP, ...env },
    console: quietConsole(),
  });
  const res = await handler(new Request(`http://localhost/${name}`, {
    method: 'POST', headers: { Authorization: 'Bearer x' }, body: JSON.stringify(body),
  }));
  return { res, seen: stripe.seen };
}

test('create-checkout: an external successUrl / cancelUrl never reaches Stripe', { skip: SKIP }, async () => {
  const { res, seen } = await call('create-checkout', { kind: 'ai_guided', successUrl: 'https://evil.example/ok', cancelUrl: 'javascript:alert(1)' });
  assert.equal(res.status, 200);
  assert.equal(seen.checkout.success_url, 'https://12circle.app/payment-success');
  assert.equal(seen.checkout.cancel_url, 'https://12circle.app/payment-cancel');
});

test('create-checkout: the web app\'s own approved origin is kept (no behaviour change for it)', { skip: SKIP }, async () => {
  const { seen } = await call('create-checkout',
    { kind: 'ai_guided', successUrl: 'https://web.12circle.app/#/payment-success', cancelUrl: 'https://web.12circle.app/#/payment-cancel' },
    { env: { CHECKOUT_REDIRECT_ORIGINS: 'https://web.12circle.app' } });
  assert.equal(seen.checkout.success_url, 'https://web.12circle.app/#/payment-success');
  assert.equal(seen.checkout.cancel_url, 'https://web.12circle.app/#/payment-cancel');
});

test('create-checkout (embedded): an external returnUrl never reaches Stripe; the session id placeholder is added', { skip: SKIP }, async () => {
  const { seen } = await call('create-checkout', { kind: 'ai_guided', embedded: true, returnUrl: 'https://12circle.app@evil.com/done' });
  assert.equal(seen.checkout.return_url, 'https://12circle.app/payment-success?session_id={CHECKOUT_SESSION_ID}');
});

test('create-checkout (embedded): an approved returnUrl with the placeholder is used as given', { skip: SKIP }, async () => {
  const { seen } = await call('create-checkout', { kind: 'ai_guided', embedded: true, returnUrl: 'https://12circle.app/checkout_complete.html?session_id={CHECKOUT_SESSION_ID}' });
  assert.equal(seen.checkout.return_url, 'https://12circle.app/checkout_complete.html?session_id={CHECKOUT_SESSION_ID}');
});

test('create-portal-session: an external returnUrl never reaches Stripe', { skip: SKIP }, async () => {
  const { res, seen } = await call('create-portal-session', { returnUrl: 'https://evil.example/account' });
  assert.equal(res.status, 200);
  assert.equal(seen.portal.return_url, 'https://12circle.app/account');
});

test('stripe-connect (onboard): an external returnUrl never reaches Stripe', { skip: SKIP }, async () => {
  const { seen } = await call('stripe-connect', { action: 'onboard', returnUrl: '//evil.com/coach-payments' });
  assert.ok(seen.link, 'an account link was requested');
  assert.equal(seen.link.return_url, 'https://12circle.app/#/coach-payments');
  assert.ok(!String(seen.link.refresh_url ?? '').includes('evil'), 'refresh_url is not client-chosen either');
});

// ── WP1 independent review W1-10 / W1-11 ────────────────────────────────────────────────────
test('W1-10: a path starting with // is refused (a host that rewrites it would emit a relative //evil Location)', { skip: NO_GUARD }, () => {
  assert.equal(guard.safeRedirect('https://12circle.app//evil.com/x', FALLBACK, origins()), FALLBACK);
});

test('W1-10: with a LIVE Stripe key, a plain-http loopback origin is not accepted from configuration', { skip: NO_GUARD }, () => {
  const live = guard.allowedOrigins({ appUrl: APP, extra: 'http://localhost:62130', live: true });
  assert.deepEqual([...live], [APP]);
  const test_ = guard.allowedOrigins({ appUrl: APP, extra: 'http://localhost:62130', live: false });
  assert.ok(test_.has('http://localhost:62130'));
});

test('W1-10: every configuration entry that is not used is reported', { skip: NO_GUARD }, () => {
  const rejected = [];
  guard.allowedOrigins({ appUrl: APP, extra: 'HTTPS://Web.12circle.app, https://web.12circle.app/path, javascript:x', onReject: (e) => rejected.push(e) });
  assert.deepEqual(rejected.sort(), ['HTTPS://Web.12circle.app', 'https://web.12circle.app/path', 'javascript:x'].sort());
});

test('W1-11: the server default follows APP_URL (a staging deployment never sends members to production)', { skip: SKIP }, async () => {
  const { seen } = await call('create-checkout', { kind: 'ai_guided', successUrl: 'https://evil.example/ok' },
    { env: { APP_URL: 'https://staging.12circle.app' } });
  assert.equal(seen.checkout.success_url, 'https://staging.12circle.app/payment-success');
  assert.equal(seen.checkout.cancel_url, 'https://staging.12circle.app/payment-cancel');
  const portal = await call('create-portal-session', { returnUrl: 'https://evil.example' }, { env: { APP_URL: 'https://staging.12circle.app' } });
  assert.equal(portal.seen.portal.return_url, 'https://staging.12circle.app/account');
});

// ── WP1 re-review W2-4 / W2-6 ───────────────────────────────────────────────────────────────
test('W2-6: an encoded slash or backslash in the path is refused (no decode-then-collapse chain)', { skip: NO_GUARD }, () => {
  for (const u of ['https://12circle.app/%2F/evil.com', 'https://12circle.app/%2f%2fevil.com', 'https://12circle.app/%5C%5Cevil.com']) {
    assert.equal(guard.safeRedirect(u, FALLBACK, origins()), FALLBACK, u);
  }
  assert.equal(guard.safeRedirect('https://12circle.app/a?next=%2F%2Fx', FALLBACK, origins()), 'https://12circle.app/a?next=%2F%2Fx',
    'an encoded slash in the QUERY is data, not a path');
});

test('W2-4: stripe-connect\'s default also follows APP_URL\'s origin (a path or trailing slash in APP_URL is not glued on)', { skip: SKIP }, async () => {
  const { seen } = await call('stripe-connect', { action: 'onboard', returnUrl: 'https://evil.example' }, { env: { APP_URL: 'https://staging.12circle.app/app/' } });
  assert.equal(seen.link.return_url, 'https://staging.12circle.app/#/coach-payments');
});
