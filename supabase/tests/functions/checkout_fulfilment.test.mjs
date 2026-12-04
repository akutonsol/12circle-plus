// stripe-webhook checkout fulfilment (payment integrity, 2026-12-03; migration 208).
//   node --test supabase/tests/functions/checkout_fulfilment.test.mjs
//
// Drives handleCheckoutEvent against a fake supabase-js client and a fake Stripe client and pins
// what is written, in what order, for every checkout event the handler accepts. The SQL half (the
// ledger state machine, its privileges, two-session races) is
// supabase/tests/local/checkout_ledger_208_replay.sh.
//
// CHECKOUT_MODULE may point at another implementation with the same export (used once, to run
// these behaviours against the pre-fix checkout branch transplanted out of index.ts; see the
// payment-integrity report). It defaults to the real module.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const FN_DIR = resolve(dirname(fileURLToPath(import.meta.url)), '../../functions/stripe-webhook');
const MODULE = process.env.CHECKOUT_MODULE ?? resolve(FN_DIR, 'checkout_fulfilment.mjs');
const { handleCheckoutEvent } = await import(pathToFileURL(MODULE).href);
const REAL = await import(pathToFileURL(resolve(FN_DIR, 'checkout_fulfilment.mjs')).href);

const CLIENT = '11111111-1111-4111-8111-111111111111';
const COACH = '22222222-2222-4222-8222-222222222222';
const PAYMENT = '33333333-3333-4333-8333-333333333333';
const PACKAGE = '44444444-4444-4444-8444-444444444444';
const EVENT_ID = '55555555-5555-4555-8555-555555555555';
const CREATED = Math.floor(Date.parse('2026-12-03T09:00:00Z') / 1000);

// ── fakes ────────────────────────────────────────────────────────────────────
// A supabase-js stand-in: every terminal call is logged in order as {table|rpc, op, payload,
// opts, filters}. `fail` names a step ('payments.update', 'client_session_credits.upsert',
// 'rpc:record_checkout_outcome', 'stripe_checkout_ledger.select', ...) that answers {error}.
// The ledger is simulated with the SAME transition rule as migration 208 so sequences can be
// driven; the SQL itself is tested on loopback.
// `subs` (optional) simulates public.subscriptions keyed on stripe_subscription_id, so a sequence
// can show what a row ENDS as: an upsert without ignoreDuplicates overwrites, with it inserts only
// when absent; an update applies its eq/neq filters (PAY-N2).
function fakeDb({ ledger = new Map(), activation = 'activated', fail = new Set(), subs = null, codes = {} } = {}) {
  const log = [];
  // `codes` (optional) gives a failing step a Postgres SQLSTATE, as PostgREST reports it ({ code }).
  const err = (step, what) => ({ message: `${what} boom`, ...(codes[step] ? { code: codes[step] } : {}) });
  const answer = (step, data) => Promise.resolve(fail.has(step) ? { data: null, error: err(step, step) } : { data, error: null });
  function builder(table) {
    const call = { table, op: null, payload: null, opts: null, filters: [] };
    const b = {
      select(cols) { call.op = call.op ?? 'select'; call.cols = cols; return b; },
      update(p) { call.op = 'update'; call.payload = p; return b; },
      upsert(p, o) { call.op = 'upsert'; call.payload = p; call.opts = o; return b; },
      insert(p) { call.op = 'insert'; call.payload = p; return b; },
      eq(c, v) { call.filters.push(['eq', c, v]); return b; },
      in(c, v) { call.filters.push(['in', c, v]); return b; },
      neq(c, v) { call.filters.push(['neq', c, v]); return b; },
      maybeSingle() {
        log.push(call);
        if (table === 'stripe_checkout_ledger') {
          const id = call.filters.find((f) => f[1] === 'checkout_session_id')?.[2];
          const row = ledger.get(id);
          return answer(`${table}.select`, row ? { state: row.state } : null);
        }
        return answer(`${table}.select`, null);
      },
      then(res, rej) {
        log.push(call);
        if (subs && table === 'subscriptions' && !fail.has(`${table}.${call.op}`)) applySubs(subs, call);
        return answer(`${table}.${call.op}`, null).then(res, rej);
      },
    };
    return b;
  }
  const db = {
    from: (t) => builder(t),
    rpc(fn, args) {
      log.push({ rpc: fn, args });
      if (fail.has(`rpc:${fn}`)) return Promise.resolve({ data: null, error: err(`rpc:${fn}`, fn) });
      if (fn === 'activate_paid_relationship') return Promise.resolve({ data: activation, error: null });
      if (fn === 'record_checkout_outcome') {
        const cur = ledger.get(args.p_session);
        if (!cur) { ledger.set(args.p_session, { ...args, state: args.p_state }); return Promise.resolve({ data: args.p_state, error: null }); }
        if (cur.state === 'awaiting_payment' && args.p_state !== 'awaiting_payment') {
          ledger.set(args.p_session, { ...cur, ...args, state: args.p_state, p_exception: args.p_exception ?? cur.p_exception });
          return Promise.resolve({ data: args.p_state, error: null });
        }
        if (cur.state !== 'awaiting_payment' && args.p_state !== 'awaiting_payment' && args.p_state !== cur.state) {
          cur.p_exception = [cur.p_exception, `contradicting ${args.p_state}`].filter(Boolean).join('; ');
          return Promise.resolve({ data: `contradicted: ${cur.state}`, error: null });
        }
        return Promise.resolve({ data: `unchanged: ${cur.state}`, error: null });
      }
      throw new Error(`unexpected rpc ${fn}`);
    },
  };
  return { db, log, ledger };
}
function applySubs(subs, call) {
  if (call.op === 'upsert') {
    const id = call.payload.stripe_subscription_id;
    if (!subs.has(id) || !call.opts?.ignoreDuplicates) subs.set(id, { ...(subs.get(id) ?? {}), ...call.payload });
  } else if (call.op === 'update') {
    for (const [id, row] of subs) {
      const ok = call.filters.every(([op, c, v]) =>
        op === 'eq' ? (c === 'stripe_subscription_id' ? id : row[c]) === v
          : op === 'neq' ? row[c] !== v : true);
      if (ok) subs.set(id, { ...row, ...call.payload });
    }
  }
}
function fakeStripe(status = 'active') {
  const calls = [];
  return { calls, subscriptions: { retrieve: async (id) => { calls.push(id); return { id, status, items: { data: [{ price: { id: 'price_1' } }] }, current_period_end: CREATED + 2592000, cancel_at_period_end: false }; } } };
}
const quiet = { warn() {}, error() {}, log() {} };
function event(type, opts = {}) {
  const { metadata, id = 'evt_1', session = 'cs_test_1', extra = {} } = opts;
  // An explicit `payment_status: undefined` must stay undefined (the missing-field case).
  const payment_status = 'payment_status' in opts ? opts.payment_status : 'paid';
  return { id, type, data: { object: { id: session, payment_status, metadata, created: CREATED, amount_total: 12000, currency: 'usd', payment_intent: 'pi_1', subscription: 'sub_1', ...extra } } };
}
const PKG = { kind: 'package', user_id: CLIENT, coach_id: COACH, package_id: PACKAGE, payment_id: PAYMENT, sessions: '5' };
const COACH_SUB = { kind: 'coach', user_id: CLIENT, coach_id: COACH };
const TICKET = { kind: 'event_ticket', user_id: CLIENT, event_id: EVENT_ID, payment_id: PAYMENT };
const PLAN = { kind: 'coach_plan', user_id: COACH, plan_tier: 'growth' };

const steps = (log) => log.map((c) => c.rpc ? `rpc:${c.rpc}` : `${c.table}.${c.op}`);
const grants = (log) => steps(log).filter((s) => s !== 'stripe_checkout_ledger.select' && s !== 'rpc:record_checkout_outcome');
const recorded = (log) => log.filter((c) => c.rpc === 'record_checkout_outcome').map((c) => c.args);
const run = (db, stripe, ev) => handleCheckoutEvent({ db, stripe, event: ev, log: quiet });

// ── W2-PAY: nothing before payment is confirmed ──────────────────────────────
test('W2-PAY: a package checkout completed UNPAID grants nothing (no paid mark, no activation, no credits)', async () => {
  const { db, log } = fakeDb(); const stripe = fakeStripe();
  await run(db, stripe, event('checkout.session.completed', { payment_status: 'unpaid', metadata: PKG }));
  assert.deepEqual(grants(log), [], `grants made: ${grants(log)}`);
  const [r] = recorded(log);
  assert.equal(r.p_state, 'awaiting_payment');
  assert.equal(r.p_exception, null, 'an ordinary delayed payment is not an exception');
});

test('W2-PAY: a coaching SUBSCRIPTION completed unpaid writes no subscription row, no relationship, no Stripe read', async () => {
  const { db, log } = fakeDb(); const stripe = fakeStripe('active');
  await run(db, stripe, event('checkout.session.completed', { payment_status: 'unpaid', metadata: COACH_SUB }));
  assert.deepEqual(grants(log), []);
  assert.deepEqual(stripe.calls, [], 'even an "active" Stripe status is not proof of payment while the session is unpaid');
});

test('W2-PAY: a coach plan or membership completed unpaid sets no capacity and records no membership', async () => {
  for (const meta of [PLAN, { kind: 'ai_guided', user_id: CLIENT }, { kind: 'self_guided', user_id: CLIENT }, { kind: 'package_monthly', user_id: CLIENT, coach_id: COACH }]) {
    const { db, log } = fakeDb(); const stripe = fakeStripe('active');
    await run(db, stripe, event('checkout.session.completed', { payment_status: 'unpaid', metadata: meta }));
    assert.deepEqual(grants(log), [], meta.kind);
  }
});

test('W2-PAY: an event ticket completed unpaid is neither marked paid nor registered', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.completed', { payment_status: 'unpaid', metadata: TICKET }));
  assert.deepEqual(grants(log), []);
});

test('async_payment_succeeded grants through the same path: paid mark, activation, credits, then the ledger LAST', async () => {
  const { db, log, ledger } = fakeDb(); const stripe = fakeStripe();
  await run(db, stripe, event('checkout.session.completed', { payment_status: 'unpaid', metadata: PKG, id: 'evt_c' }));
  await run(db, stripe, event('checkout.session.async_payment_succeeded', { payment_status: 'paid', metadata: PKG, id: 'evt_s' }));
  assert.deepEqual(steps(log), [
    'stripe_checkout_ledger.select', 'rpc:record_checkout_outcome',
    'stripe_checkout_ledger.select', 'payments.update', 'rpc:activate_paid_relationship', 'client_session_credits.upsert', 'rpc:record_checkout_outcome',
  ]);
  assert.equal(ledger.get('cs_test_1').state, 'fulfilled');
  const credit = log.find((c) => c.table === 'client_session_credits');
  assert.deepEqual(credit.opts, { onConflict: 'payment_id', ignoreDuplicates: true });
  assert.equal(credit.payload.sessions_total, 5);
});

test('async_payment_succeeded for a coaching subscription records the subscription and activates (live status)', async () => {
  const { db, log } = fakeDb(); const stripe = fakeStripe('active');
  await run(db, stripe, event('checkout.session.async_payment_succeeded', { metadata: COACH_SUB }));
  assert.deepEqual(grants(log), ['subscriptions.upsert', 'subscriptions.update', 'rpc:activate_paid_relationship']);
  assert.deepEqual(stripe.calls, ['sub_1']);
});

test('async_payment_failed grants nothing, marks only a PENDING payment failed, records payment_failed', async () => {
  const { db, log, ledger } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.async_payment_failed', { payment_status: 'unpaid', metadata: PKG }));
  assert.deepEqual(grants(log), ['payments.update']);
  const upd = log.find((c) => c.table === 'payments');
  assert.deepEqual(upd.payload, { status: 'failed' });
  assert.deepEqual(upd.filters, [['eq', 'id', PAYMENT], ['eq', 'status', 'pending']], 'never demotes a paid row');
  assert.equal(ledger.get('cs_test_1').state, 'payment_failed');
});

test('a late completed(unpaid) after the async success changes nothing (Stripe does not order deliveries)', async () => {
  const { db, log, ledger } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.async_payment_succeeded', { metadata: PKG, id: 'evt_s' }));
  const n = log.length;
  const r = await run(db, fakeStripe(), event('checkout.session.completed', { payment_status: 'unpaid', metadata: PKG, id: 'evt_c' }));
  assert.deepEqual(steps(log.slice(n)), ['stripe_checkout_ledger.select']);
  assert.equal(r.outcome, 'already fulfilled');
  assert.equal(ledger.get('cs_test_1').state, 'fulfilled');
});

test('no_payment_required fulfils (UNCHANGED behaviour; Stripe owes nothing, e.g. a trial)', async () => {
  const { db, log } = fakeDb(); const stripe = fakeStripe('trialing');
  await run(db, stripe, event('checkout.session.completed', { payment_status: 'no_payment_required', metadata: COACH_SUB }));
  assert.deepEqual(grants(log), ['subscriptions.upsert', 'subscriptions.update', 'rpc:activate_paid_relationship']);
});

test('an unrecognised or missing payment_status grants nothing and is recorded for review (fail closed)', async () => {
  for (const ps of [undefined, null, '', 'PAID', 'processing']) {
    const { db, log } = fakeDb();
    await run(db, fakeStripe(), event('checkout.session.completed', { payment_status: ps, metadata: PKG }));
    assert.deepEqual(grants(log), [], String(ps));
    const [r] = recorded(log);
    assert.equal(r.p_state, 'awaiting_payment');
    assert.match(r.p_exception, /unrecognised payment_status/);
  }
});

test('async_payment_succeeded on a session that is not paid grants nothing (recorded)', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.async_payment_succeeded', { payment_status: 'unpaid', metadata: PKG }));
  assert.deepEqual(grants(log), []);
  assert.match(recorded(log)[0].p_exception, /async_payment_succeeded with payment_status "unpaid"/);
});

// ── replays and duplicates ───────────────────────────────────────────────────
test('a replayed event for a fulfilled session writes NOTHING (no re-registration, no capacity reset)', async () => {
  for (const meta of [PKG, TICKET, PLAN, COACH_SUB]) {
    const ledger = new Map([['cs_test_1', { state: 'fulfilled' }]]);
    const { db, log } = fakeDb({ ledger }); const stripe = fakeStripe();
    const r = await run(db, stripe, event('checkout.session.completed', { metadata: meta }));
    assert.deepEqual(steps(log), ['stripe_checkout_ledger.select'], meta.kind);
    assert.equal(r.outcome, 'already fulfilled');
    assert.deepEqual(stripe.calls, []);
  }
});

test('the same paid event delivered twice grants once and records once (second delivery is a read)', async () => {
  const { db, log } = fakeDb();
  const ev = event('checkout.session.completed', { metadata: PKG });
  await run(db, fakeStripe(), ev);
  await run(db, fakeStripe(), ev);
  assert.equal(log.filter((c) => c.table === 'client_session_credits').length, 1);
  assert.equal(recorded(log).length, 1);
});

test('a terminal outcome Stripe later contradicts is recorded for review and acted on not at all', async () => {
  const ledger = new Map([['cs_test_1', { state: 'fulfilled' }]]);
  const { db, log } = fakeDb({ ledger });
  const r = await run(db, fakeStripe(), event('checkout.session.async_payment_failed', { payment_status: 'unpaid', metadata: PKG }));
  assert.deepEqual(grants(log), [], 'no payments write: a paid row is not touched');
  assert.equal(r.outcome, 'contradicted: fulfilled');
  const ledger2 = new Map([['cs_test_1', { state: 'payment_failed' }]]);
  const f = fakeDb({ ledger: ledger2 });
  const r2 = await run(f.db, fakeStripe(), event('checkout.session.async_payment_succeeded', { metadata: PKG }));
  assert.deepEqual(grants(f.log), [], 'a success after a recorded failure grants nothing automatically');
  assert.equal(r2.outcome, 'contradicted: payment_failed');
});

// ── 'left' and other paid-but-not-granted outcomes ───────────────────────────
test("P2-3: a paid purchase 204 leaves ('left:') answers normally (200) and is recorded with ids, parties and amount", async () => {
  const { db, log, ledger } = fakeDb({ activation: 'left: purchase predates the cancellation' });
  const r = await run(db, fakeStripe(), event('checkout.session.completed', { metadata: PKG, id: 'evt_left' }));
  assert.equal(r.outcome, 'fulfilled');
  const [rec] = recorded(log);
  assert.equal(rec.p_state, 'fulfilled');
  assert.equal(rec.p_relationship_outcome, 'left: purchase predates the cancellation');
  assert.match(rec.p_exception, /relationship was not activated \(left: purchase predates the cancellation\)/);
  assert.equal(rec.p_event_id, 'evt_left');
  assert.equal(rec.p_session, 'cs_test_1');
  assert.equal(rec.p_user, CLIENT); assert.equal(rec.p_coach, COACH); assert.equal(rec.p_payment, PAYMENT);
  assert.equal(rec.p_amount_total, 12000); assert.equal(rec.p_currency, 'usd');
  assert.equal(ledger.get('cs_test_1').state, 'fulfilled');
  // UNCHANGED (owner decision, see report): the credits the client paid for are still granted.
  assert.ok(steps(log).includes('client_session_credits.upsert'));
});

test("a 'left' coaching SUBSCRIPTION is recorded too (Stripe keeps billing it: the owner's call)", async () => {
  const { db, log } = fakeDb({ activation: 'left: purchase predates the cancellation' });
  await run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB }));
  assert.match(recorded(log)[0].p_exception, /not activated/);
});

test('session credits are never granted without a payment id (no conflict target); recorded instead', async () => {
  for (const payment_id of [undefined, '']) {
    const { db, log } = fakeDb();
    await run(db, fakeStripe(), event('checkout.session.completed', { metadata: { ...PKG, payment_id } }));
    assert.ok(!steps(log).includes('client_session_credits.upsert'), String(payment_id));
    assert.ok(!steps(log).includes('payments.update'));
    assert.match(recorded(log)[0].p_exception, /5 session credit\(s\) not granted: no payment record/);
  }
});

// ── retry safety (requirement d) ─────────────────────────────────────────────
test('a failure mid-way throws (500) BEFORE the ledger is written, and the redelivery completes every grant', async () => {
  const ledger = new Map();
  const first = fakeDb({ ledger, fail: new Set(['client_session_credits.upsert']) });
  const ev = event('checkout.session.completed', { metadata: PKG });
  await assert.rejects(run(first.db, fakeStripe(), ev), /grant session credits failed/);
  assert.deepEqual(recorded(first.log), [], 'nothing recorded: the redelivery must not be short-circuited');
  assert.equal(ledger.size, 0);
  const retry = fakeDb({ ledger });
  await run(retry.db, fakeStripe(), ev);
  assert.deepEqual(grants(retry.log), ['payments.update', 'rpc:activate_paid_relationship', 'client_session_credits.upsert']);
  assert.equal(ledger.get('cs_test_1').state, 'fulfilled');
});

test('each failing step answers 500 (throws); a failed ledger read grants nothing', async () => {
  for (const step of ['stripe_checkout_ledger.select', 'payments.update', 'rpc:activate_paid_relationship', 'client_session_credits.upsert', 'rpc:record_checkout_outcome']) {
    const { db, log } = fakeDb({ fail: new Set([step]) });
    await assert.rejects(run(db, fakeStripe(), event('checkout.session.completed', { metadata: PKG })), /failed/, step);
    if (step === 'stripe_checkout_ledger.select') assert.deepEqual(grants(log), []);
  }
  for (const step of ['subscriptions.upsert', 'subscriptions.update', 'user_profiles.update']) {
    const { db } = fakeDb({ fail: new Set([step]) });
    await assert.rejects(run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: PLAN })), /failed/, step);
  }
});

test('an unexpected ledger answer throws rather than being read as success', async () => {
  const { db } = fakeDb();
  const orig = db.rpc.bind(db);
  db.rpc = (fn, args) => fn === 'record_checkout_outcome' ? Promise.resolve({ data: null, error: null }) : orig(fn, args);
  await assert.rejects(run(db, fakeStripe(), event('checkout.session.completed', { metadata: PKG })), /unexpected result/);
});

// ── unchanged behaviour that must stay ───────────────────────────────────────
test('a paid coach plan sets capacity only while Stripe reports the plan live', async () => {
  const live = fakeDb();
  await run(live.db, fakeStripe('active'), event('checkout.session.completed', { metadata: PLAN }));
  const cap = live.log.find((c) => c.table === 'user_profiles');
  assert.deepEqual(cap.payload, { max_clients: 100 });
  for (const status of ['incomplete', 'canceled', 'past_due', 'unpaid', 'incomplete_expired']) {
    const dead = fakeDb();
    await run(dead.db, fakeStripe(status), event('checkout.session.completed', { metadata: PLAN }));
    assert.ok(!steps(dead.log).includes('user_profiles.update'), status);
    assert.ok(steps(dead.log).includes('subscriptions.upsert'), `${status}: the row still mirrors Stripe`);
  }
});

test('a paid coaching subscription that Stripe reports not live records the row but activates nothing', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe('incomplete'), event('checkout.session.completed', { metadata: COACH_SUB }));
  assert.deepEqual(grants(log), ['subscriptions.upsert', 'subscriptions.update']);
});

test('a paid event ticket: payment marked paid, then the registration upserted on (event_id,user_id)', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.completed', { metadata: TICKET }));
  assert.deepEqual(grants(log), ['payments.update', 'event_registrations.upsert', 'event_registrations.update']);
  assert.deepEqual(log.find((c) => c.table === 'event_registrations').opts, { onConflict: 'event_id,user_id', ignoreDuplicates: true });
});

test('activation passes Stripe session.created (unchanged; F13 is the owner\'s)', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.completed', { metadata: PKG }));
  const act = log.find((c) => c.rpc === 'activate_paid_relationship');
  assert.equal(act.args.p_purchased_at, new Date(CREATED * 1000).toISOString());
});

test('a session this app did not create (no kind) is ignored, as before', async () => {
  const { db, log } = fakeDb();
  const r = await run(db, fakeStripe(), event('checkout.session.completed', { metadata: {} }));
  assert.equal(r.outcome, 'ignored');
  assert.deepEqual(log, []);
});

test('a non-checkout event or a malformed one is refused', async () => {
  const { db } = fakeDb();
  await assert.rejects(run(db, fakeStripe(), event('invoice.paid', { metadata: PKG })), /not a checkout event/);
  await assert.rejects(run(db, fakeStripe(), { type: 'checkout.session.completed', data: { object: { id: 'cs' } } }), /without an id/);
  await assert.rejects(run(db, fakeStripe(), { id: 'e', type: 'checkout.session.completed', data: { object: {} } }), /session id/);
});

// ── the pure rule ────────────────────────────────────────────────────────────
test('paymentGate: the whole table', () => {
  const g = REAL.paymentGate;
  assert.equal(g('checkout.session.completed', 'paid').action, 'fulfil');
  assert.equal(g('checkout.session.completed', 'no_payment_required').action, 'fulfil');
  assert.equal(g('checkout.session.completed', 'unpaid').action, 'await');
  assert.equal(g('checkout.session.completed', 'unpaid').exception, undefined);
  assert.equal(g('checkout.session.completed', 'weird').action, 'await');
  assert.ok(g('checkout.session.completed', 'weird').exception);
  assert.equal(g('checkout.session.async_payment_succeeded', 'paid').action, 'fulfil');
  assert.equal(g('checkout.session.async_payment_succeeded', 'no_payment_required').action, 'await');
  assert.equal(g('checkout.session.async_payment_failed', 'unpaid').action, 'fail');
  assert.equal(g('checkout.session.async_payment_failed', 'paid').action, 'fail');
  assert.throws(() => g('checkout.session.expired', 'unpaid'), /not a checkout event/);
});

// ── wiring ───────────────────────────────────────────────────────────────────
test('wiring: index.ts sends exactly the three checkout events to the module, after the signature check', () => {
  const src = readFileSync(resolve(FN_DIR, 'index.ts'), 'utf8');
  const cases = [...src.matchAll(/case '([a-z_.]+)':/g)].map((m) => m[1]);
  assert.deepEqual(cases.filter((c) => c.startsWith('checkout.')), [...REAL.CHECKOUT_EVENTS]);
  const verify = src.indexOf('constructEventAsync(');
  const call = src.indexOf('await handleCheckoutEvent(');
  assert.ok(verify > 0 && call > verify, 'the checkout handler runs only on a verified event');
  for (const grant of ["from('client_session_credits')", "from('event_registrations')", "from('payments')", 'activatePaidRelationship', 'max_clients']) {
    assert.ok(!src.includes(grant), `index.ts must not grant directly any more: ${grant}`);
  }
});

test('wiring: the module grants only after the payment gate and records the ledger last', () => {
  const src = readFileSync(resolve(FN_DIR, 'checkout_fulfilment.mjs'), 'utf8');
  const h = src.slice(src.indexOf('export async function handleCheckoutEvent'));
  const gate = h.indexOf('paymentGate(event.type, session.payment_status)');
  const read = h.indexOf(".from('stripe_checkout_ledger')");
  const fulfilCall = h.indexOf('await fulfil(');
  const finalRecord = h.indexOf("record('fulfilled', granted)");
  assert.ok(gate > 0 && read > gate && fulfilCall > read && finalRecord > fulfilCall);
  assert.ok(!/\.from\(\s*['"]stripe_checkout_ledger['"]\s*\)\s*\.(insert|upsert|update|delete)/.test(src), 'the ledger is written only through record_checkout_outcome');
});

test('create-checkout: no one-time checkout opens without its pending payment row', () => {
  const src = readFileSync(resolve(FN_DIR, '../create-checkout/index.ts'), 'utf8');
  const inserts = src.split(".from('payments').insert(").slice(1);
  assert.equal(inserts.length, 2, 'event_ticket and package');
  for (const rest of inserts) {
    const after = rest.slice(0, rest.indexOf('mode = '));
    assert.match(after, /if \(payError \|\| !pay\?\.id\) return json\(/, 'a failed insert must stop the checkout');
  }
  assert.ok(!src.includes('pendingPaymentId = pay?.id ?? null'), 'the silent fallback is gone');
});

test('create-checkout: a purchase still clearing (ledger awaiting_payment) blocks buying the same thing again', () => {
  const src = readFileSync(resolve(FN_DIR, '../create-checkout/index.ts'), 'utf8');
  const i = src.indexOf(".from('stripe_checkout_ledger')");
  assert.ok(i > 0);
  const q = src.slice(i, src.indexOf('maybeSingle()', i));
  assert.match(q, /\.eq\('user_id', user\.id\)/);
  assert.match(q, /\.eq\('state', 'awaiting_payment'\)/);
  assert.match(q, /\.in\('kind', sameProduct\[kind\]\)/);
  const tail = src.slice(i, i + 2000);
  assert.match(tail, /if \(waitingError\)[\s\S]{0,120}503/, 'unknown is not "none"');
  assert.match(tail, /code: 'already_subscribed'/, 'the app shows this refusal (payment_service.dart checkoutRefusal)');
  assert.ok(i < src.indexOf('stripe.checkout.sessions.create('), 'checked before any session is created');
});

test('subscription.deleted: the coach is told "coaching has ended" only by the delivery that ended it', () => {
  // Phase 6 (R2-9, migration 245) -- moved pin, disclosed: the end and the notice are one transaction
  // in end_coaching_for_subscription. The webhook calls it with 'billing' and a failure is a 500; the
  // SQL ends only ACTIVE coaching and returns before notifying when it ended nothing (a redelivery).
  // Behaviour: supabase/tests/local/payment_lifecycle_245_replay.sql E01-E03.
  const src = readFileSync(resolve(FN_DIR, 'index.ts'), 'utf8');
  const del = src.slice(src.indexOf("if (event.type === 'customer.subscription.deleted') {\n          const { data: row"));
  assert.match(del, /db\.rpc\('end_coaching_for_subscription', \{\s*p_subscription: row\.id, p_by: 'billing',?\s*\}\)/);
  assert.match(del, /if \(endError\) throw/, 'a failed end is a 500, not a silent 200');
  assert.ok(!del.includes(".from('coach_client_relationships')") && !del.includes(".from('notifications').insert("),
    'no separate relationship write or notice insert that could diverge');
  const mig = readFileSync(resolve(FN_DIR, '../../migrations/245_payment_lifecycle_integrity.sql'), 'utf8');
  const fn = mig.slice(mig.indexOf('FUNCTION public.end_coaching_for_subscription'));
  const billing = fn.slice(fn.indexOf("IF p_by = 'billing' THEN"), fn.indexOf('ELSE'));
  assert.match(billing, /status = 'active'/, 'billing ends only active coaching');
  const ret = fn.indexOf('IF v_ended = 0 THEN');
  assert.ok(ret > 0 && ret < fn.indexOf('INSERT INTO public.notifications'), 'nothing ended -> nothing sent');
});

// ── Core follow-ups 2026-12-03: PAY-N2 / N3 / N4 / N5 ─────────────────────────
test('PAY-N2: a checkout racing the deletion does not write a canceled subscription back to live', async () => {
  // Stripe answered the checkout's read while the subscription was live; before the checkout's
  // write landed, customer.subscription.deleted marked the row canceled. 'canceled' is terminal in
  // Stripe (K-23): no write from a stale read may revive it.
  const subs = new Map([['sub_1', { stripe_subscription_id: 'sub_1', user_id: CLIENT, kind: 'coach', coach_id: COACH, status: 'canceled', canceled_at: '2026-12-03T09:05:00.000Z' }]]);
  const { db } = fakeDb({ subs });
  await run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB }));
  const row = subs.get('sub_1');
  assert.equal(row.status, 'canceled', 'THE defect: the stale "active" overwrote the cancellation');
  assert.equal(row.canceled_at, '2026-12-03T09:05:00.000Z');
});

test('PAY-N2: a first checkout still creates the row, and a live row still follows Stripe', async () => {
  const subs = new Map();
  const first = fakeDb({ subs });
  await run(first.db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB }));
  assert.equal(subs.get('sub_1').status, 'active');
  assert.equal(subs.get('sub_1').user_id, CLIENT);
  subs.set('sub_1', { ...subs.get('sub_1'), status: 'past_due' });
  const again = fakeDb({ subs });
  await run(again.db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB, id: 'evt_2', session: 'cs_test_2' }));
  assert.equal(subs.get('sub_1').status, 'active', 'a non-canceled row is still brought up to date');
});

test('PAY-N2: the subscription write keeps its conflict target and is checked', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB }));
  const up = log.find((c) => c.table === 'subscriptions' && c.op === 'upsert');
  assert.equal(up.opts.onConflict, 'stripe_subscription_id');
  for (const step of ['subscriptions.upsert', 'subscriptions.update']) {
    const f = fakeDb({ fail: new Set([step]) });
    await assert.rejects(run(f.db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB })), /record subscription failed/, step);
  }
});

const webhookSrc = () => readFileSync(resolve(FN_DIR, 'index.ts'), 'utf8');
const deletedBranchOf = (src) => {
  const i = src.indexOf("case 'customer.subscription.deleted': {");
  return src.slice(i, src.indexOf('    }\n    return new Response(', i));
};

test('PAY-N3: a redelivered deletion without canceled_at keeps the first recorded cancellation time', () => {
  const del = deletedBranchOf(webhookSrc());
  // Stripe's own canceled_at is still written as delivered (Q11: preferred) ...
  assert.match(del, /if \(sub\.canceled_at\) \{?\s*fields\.canceled_at = new Date\(sub\.canceled_at \* 1000\)\.toISOString\(\)/);
  // ... but the fallback moment is never part of the unconditional status update ...
  assert.ok(!/fields\.canceled_at = sub\.canceled_at\s*\?[\s\S]{0,120}: new Date\(\)\.toISOString\(\)/.test(del),
    'THE defect: every redelivery re-stamped canceled_at with the moment it was handled');
  // ... it is written by its own checked update, only where nothing is recorded yet.
  const status = del.indexOf("'update subscription status'");
  const stamp = del.indexOf(".is('canceled_at', null)");
  assert.ok(status > 0 && stamp > status, 'the first-value-wins stamp follows the status write');
  assert.match(del.slice(stamp - 300, stamp + 120), /\.update\(\{ canceled_at: [a-zA-Z]+ \}\)[\s\S]*\.is\('canceled_at', null\)[\s\S]*must\(|must\([\s\S]*\.update\(\{ canceled_at: [a-zA-Z]+ \}\)[\s\S]*\.is\('canceled_at', null\)/);
});

test('PAY-N5: the "coaching has ended" notice cannot be refused silently', () => {
  // Phase 6 (R2-9, migration 245) -- moved pin, disclosed: the notice is written inside
  // end_coaching_for_subscription, in the same transaction as the end. A refused notice now fails the
  // whole call; the webhook reads that {error} and answers 500, so Stripe redelivers and the notice is
  // sent with the end (it used to be logged and lost). Behaviour: 245 replay E06/E07.
  const del = deletedBranchOf(webhookSrc());
  assert.ok(!del.includes(".from('notifications').insert("), 'no separate notice insert');
  const i = del.indexOf("db.rpc('end_coaching_for_subscription'");
  assert.ok(i > 0);
  assert.match(del.slice(Math.max(0, i - 80), i), /const \{ error: endError \} = await\s*$/, 'supabase-js answers {error}, it does not throw');
  assert.match(del.slice(i, i + 400), /if \(endError\) throw/);
});

test('PAY-N4: create-checkout stops (503) when the session id cannot be stored on the pending payment', () => {
  const src = readFileSync(resolve(FN_DIR, '../create-checkout/index.ts'), 'utf8');
  const created = src.indexOf('stripe.checkout.sessions.create(');
  const after = src.slice(created);
  const w = after.indexOf('.update({ stripe_checkout_session_id: session.id })');
  assert.ok(w > 0);
  const near = after.slice(Math.max(0, w - 200), w + 700);
  assert.match(near, /const \{ error: sessionIdError \} = await db\.from\('payments'\)/, 'THE defect: the write was awaited and its {error} ignored');
  assert.match(near, /if \(sessionIdError\) \{[\s\S]*stripe\.checkout\.sessions\.expire\(session\.id\)[\s\S]*return json\(\{ error: 'Could not start checkout\. Try again\.' \}, 503\)/,
    'the unreachable session is expired and the client is told to retry; no session is handed out');
  assert.ok(w < after.indexOf('return embedded'), 'checked before the session is returned');
  // The Connect split recorded on the same pending row is checked too, before any session exists.
  const split = src.indexOf("// Record the split on the pending payment row (one-time packages).");
  assert.ok(split > 0 && split < created);
  assert.match(src.slice(split, created), /const \{ error: splitError \} = await db\.from\('payments'\)\.update\([\s\S]*if \(splitError\) return json\(\{ error: 'Could not start checkout\. Try again\.' \}, 503\)/);
});

// ── Payment review 2 (R2-F9) and integration review 5 (R5-F7) ────────────────
test('R2-F9: a paid coaching subscription that is not live at fulfilment is recorded for review, activation policy unchanged', async () => {
  for (const status of ['incomplete', 'past_due']) {
    const { db, log } = fakeDb();
    const r = await run(db, fakeStripe(status), event('checkout.session.completed', { metadata: COACH_SUB }));
    assert.ok(!steps(log).includes('rpc:activate_paid_relationship'), `${status}: still not activated (unchanged)`);
    const [rec] = recorded(log);
    assert.equal(rec.p_state, 'fulfilled');
    assert.match(rec.p_exception ?? '', new RegExp(`subscription was ${status} at fulfilment`),
      `THE defect: recorded fulfilled with no exception, and nothing ever activates it later (${status})`);
    assert.equal(r.outcome, 'fulfilled');
  }
  for (const kind of [PKG, { ...COACH_SUB, kind: 'package_monthly', package_id: PACKAGE }]) {
    const { db, log } = fakeDb();
    await run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: kind }));
    assert.equal(recorded(log)[0].p_exception, null, `${kind.kind}: a live or one-time purchase is not flagged`);
  }
});

test('R2-F9: a not-live platform membership (no coach) is not flagged as a coaching exception', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe('incomplete'), event('checkout.session.completed', { metadata: { kind: 'self_guided', user_id: CLIENT } }));
  assert.equal(recorded(log)[0].p_exception, null);
});

test('R5-F7: a late paid ticket grant never resets an existing registration (checked in stays attended)', async () => {
  const { db, log } = fakeDb();
  await run(db, fakeStripe(), event('checkout.session.completed', { metadata: TICKET }));
  const regs = log.filter((c) => c.table === 'event_registrations');
  const up = regs.find((c) => c.op === 'upsert');
  assert.deepEqual(up.opts, { onConflict: 'event_id,user_id', ignoreDuplicates: true },
    "THE defect: the upsert's DO UPDATE wrote status 'registered' over an attended registration");
  const upd = regs.find((c) => c.op === 'update');
  assert.ok(upd, 'an existing registration is still marked paid');
  assert.deepEqual(upd.payload, { paid: true, payment_id: PAYMENT });
  assert.ok(!('status' in upd.payload) && !('checked_in_at' in upd.payload));
  assert.deepEqual(upd.filters, [['eq', 'event_id', EVENT_ID], ['eq', 'user_id', CLIENT]]);
});

// ── R1-4 / R2-5 (Phase 5): a grant that can NEVER succeed is recorded, not retried for three days ──
// A grant refused by a foreign key (23503: the purchaser's or coach's profile, or the event, is gone)
// or a subscription Stripe no longer has (resource_missing) fails identically on every redelivery:
// answering 500 meant Stripe retried until it gave up, the ledger was never written, and money taken
// left no needs_review row. Transient failures still throw (500) -- covered above.
const fk = (step) => ({ fail: new Set([step]), codes: { [step]: '23503' } });

test('R1-4: a coaching subscription whose purchaser is gone (FK 23503) is recorded for review and answers normally', async () => {
  const { db, log, ledger } = fakeDb(fk('subscriptions.upsert'));
  const r = await run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB }));
  assert.equal(r.outcome, 'fulfilled');
  const [rec] = recorded(log);
  assert.equal(rec.p_state, 'fulfilled');
  assert.match(rec.p_exception, /record subscription failed/);
  assert.match(rec.p_exception, /23503/);
  assert.match(rec.p_exception, /not retried/);
  assert.ok(!steps(log).includes('rpc:activate_paid_relationship'), 'nothing granted after the permanent failure');
  // the redelivery is a read: already fulfilled
  const again = fakeDb({ ledger });
  assert.equal((await run(again.db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB }))).outcome, 'already fulfilled');
  assert.deepEqual(grants(again.log), []);
  assert.equal(ledger.get('cs_test_1').state, 'fulfilled');
});

test("R2-5: a package whose coach's account is gone (activation FK 23503) is recorded; credits are not granted", async () => {
  const { db, log } = fakeDb(fk('rpc:activate_paid_relationship'));
  const r = await run(db, fakeStripe(), event('checkout.session.completed', { metadata: PKG }));
  assert.equal(r.outcome, 'fulfilled');
  assert.deepEqual(grants(log), ['payments.update', 'rpc:activate_paid_relationship'], 'the payment is still marked paid (money was taken)');
  assert.match(recorded(log)[0].p_exception, /activate relationship failed[\s\S]*23503/);
});

test('R2-5: an event deleted while its ticket payment cleared (registration FK 23503) is recorded, payment kept paid', async () => {
  const { db, log } = fakeDb(fk('event_registrations.upsert'));
  const r = await run(db, fakeStripe(), event('checkout.session.async_payment_succeeded', { metadata: TICKET }));
  assert.equal(r.outcome, 'fulfilled');
  assert.deepEqual(grants(log), ['payments.update', 'event_registrations.upsert']);
  assert.match(recorded(log)[0].p_exception, /grant event registration failed[\s\S]*23503/);
});

test('R2-5: a subscription Stripe no longer has (resource_missing) is recorded, nothing granted', async () => {
  const { db, log } = fakeDb();
  const stripe = { calls: [], subscriptions: { retrieve: async () => { const e = new Error('No such subscription: sub_1'); e.code = 'resource_missing'; e.statusCode = 404; throw e; } } };
  const r = await run(db, stripe, event('checkout.session.completed', { metadata: COACH_SUB }));
  assert.equal(r.outcome, 'fulfilled');
  assert.deepEqual(grants(log), []);
  assert.match(recorded(log)[0].p_exception, /resource_missing/);
});

test('R1-4: any OTHER failure code still answers 500 so Stripe redelivers (a timeout, a serialization failure, a Stripe outage)', async () => {
  for (const code of ['57014', '40001', '08006']) {
    const { db, log } = fakeDb({ fail: new Set(['subscriptions.upsert']), codes: { 'subscriptions.upsert': code } });
    await assert.rejects(run(db, fakeStripe('active'), event('checkout.session.completed', { metadata: COACH_SUB })), /record subscription failed/, code);
    assert.deepEqual(recorded(log), [], code);
  }
  const { db } = fakeDb();
  const down = { subscriptions: { retrieve: async () => { const e = new Error('api down'); e.code = 'api_error'; throw e; } } };
  await assert.rejects(run(db, down, event('checkout.session.completed', { metadata: COACH_SUB })), /api down/);
});
