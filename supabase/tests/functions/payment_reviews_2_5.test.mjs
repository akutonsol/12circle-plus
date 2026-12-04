// Payment review 2 (R2-F3, R2-F10, R2-F11e, R2-F11g) and integration review 5 (R5-F2, R5-F8 contract
// pin) -- the edge-function halves that run under Deno only, pinned on their source the way
// checkout_fulfilment.test.mjs pins create-checkout (index.ts imports esm.sh and calls Deno.serve,
// so Node cannot load it).
//   node --test supabase/tests/functions/payment_reviews_2_5.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';

const FN = resolve(dirname(fileURLToPath(import.meta.url)), '../../functions');
const read = (p) => readFileSync(resolve(FN, p), 'utf8');
const code = (src) => src.split('\n').filter((l) => !l.trimStart().startsWith('//')).join('\n');
const checkout = () => code(read('create-checkout/index.ts'));
const beforeStripe = (src) => src.slice(0, src.indexOf('stripe.customers.create('));

test('R2-F3: an inactive package is not for sale (active = true, 404 otherwise) -- before any Stripe call or payment row', () => {
  const src = checkout();
  const pre = beforeStripe(src);
  const q = pre.slice(pre.indexOf(".from('coach_packages')"));
  assert.ok(pre.includes(".from('coach_packages')"), 'the package is read before the Stripe customer is created');
  assert.match(q.slice(0, 300), /\.eq\('active', true\)/, 'THE defect: an inactive package could be bought');
  assert.match(q.slice(0, 700), /if \(!\w+\) return json\(\{ error: 'Package not found' \}, 404\)/);
  // and the branch that prices it reads only an active package too
  const branch = src.slice(src.indexOf("} else if (kind === 'package') {"));
  assert.match(branch.slice(0, 900), /\.from\('coach_packages'\)[\s\S]{0,200}\.eq\('active', true\)/);
  assert.ok(branch.indexOf("'active', true") < branch.indexOf(".from('payments').insert("), 'no payment row for an inactive package');
});

test('R2-F10: a coach cannot buy its own coaching subscription or its own package (400 before any Stripe call)', () => {
  const pre = beforeStripe(checkout());
  assert.match(pre, /if \(kind === 'coach' && coachId === user\.id\) return json\(\{ error: [^}]+\}, 400\)/,
    'THE defect: coachId === user.id was sold');
  assert.match(pre, /\.coach_id === user\.id\) return json\(\{ error: [^}]+\}, 400\)/, 'own package');
});

test('R5-F2: an event ticket is not sold twice -- a paid registration, or a payment still clearing for that event', () => {
  const pre = beforeStripe(checkout());
  const i = pre.indexOf("if (kind === 'event_ticket'");
  assert.ok(i > 0, 'THE defect: event_ticket had no already-bought check');
  const block = pre.slice(i, i + 2600);
  assert.match(block, /\.from\('event_registrations'\)[\s\S]{0,200}\.eq\('event_id', eventId\)[\s\S]{0,120}\.eq\('user_id', user\.id\)[\s\S]{0,80}\.eq\('paid', true\)/);
  assert.match(block, /\.from\('stripe_checkout_ledger'\)[\s\S]{0,200}payments!inner\(event_id\)[\s\S]{0,300}\.eq\('payments\.event_id', eventId\)/,
    'the ledger has no event_id: the clearing payment is found through its payment row');
  assert.match(block, /\.eq\('state', 'awaiting_payment'\)/);
  assert.match(block, /\.eq\('user_id', user\.id\)/);
  const answers = block.match(/return json\(\{[\s\S]*?\}, 409\)/g) ?? [];
  assert.equal(answers.length, 2);
  for (const a of answers) assert.match(a, /code: 'already_subscribed'/, 'the app shows this refusal (checkoutRefusal)');
  assert.ok(answers.some((a) => /paymentProcessing: true/.test(a)));
  assert.equal((block.match(/Error\) return json\(\{ error: [^}]+\}, 503\)/g) ?? []).length, 2, 'unknown is not "none"');
});

test('R5-F8 contract: every "still processing" refusal keeps code already_subscribed (payment_service.dart checkoutRefusal keys on it)', () => {
  const src = checkout();
  const n = (src.match(/paymentProcessing: true/g) ?? []).length;
  assert.ok(n >= 2, 'subscriptions (208) and event tickets (R5-F2)');
  for (const m of src.matchAll(/paymentProcessing: true/g)) {
    const around = src.slice(Math.max(0, m.index - 400), m.index + 80);
    assert.match(around, /code: 'already_subscribed'/);
    assert.match(around, /, 409\)|status: 409|\}, 409/);
  }
});

test('R2-F11e: the webhook answers 500 before any processing when its signing secret is unset', () => {
  const src = code(read('stripe-webhook/index.ts'));
  const serve = src.slice(src.indexOf('Deno.serve('));
  const guard = serve.search(/if \(!WEBHOOK_SECRET\)/);
  assert.ok(guard > 0, "THE defect: WEBHOOK_SECRET ?? '' verified signatures against an empty secret");
  assert.ok(guard < serve.indexOf("req.headers.get('stripe-signature')") && guard < serve.indexOf('req.text()'));
  assert.match(serve.slice(guard, guard + 300), /status: 500/);
});

test('R2-F11g: update-subscription checks its local write after Stripe changed the plan', () => {
  const src = code(read('update-subscription/index.ts'));
  const w = src.indexOf(".from('subscriptions').update({\n      kind: newKind");
  assert.ok(w > 0);
  const before = src.slice(w - 80, w);
  assert.match(before, /const \{ error: \w+ \} = await db\s*$/, 'THE defect: {error} ignored, the plan swap said ok');
  assert.match(src.slice(w, w + 900), /if \(\w+Error\) \{[\s\S]*console\.error\([\s\S]*return json\(\{[\s\S]*\}, 500\)/);
});

test('R2-F11g: cancel-subscription checks the subscription and relationship writes, and logs a refused notice', () => {
  const src = code(read('cancel-subscription/index.ts'));
  const tail = src.slice(src.indexOf("// Reflect locally now") >= 0 ? src.indexOf('Reflect locally now') : src.indexOf(".update({ status: 'canceled', cancel_at_period_end: false })") - 200);
  assert.match(tail, /const \{ error: subError \} = await db\.from\('subscriptions'\)\s*\.update\(\{ status: 'canceled', cancel_at_period_end: false \}\)/, 'THE defect: unchecked');
  assert.match(tail, /if \(subError\) \{[\s\S]{0,300}return json\(\{[\s\S]*?\}, 500\)/);
  // Phase 6 (R2-9, migration 245) -- moved pin, disclosed: the relationship end and the coach's notice
  // are one transaction (end_coaching_for_subscription); its {error} is checked and answered 500, so
  // a refused notice can no longer be merely logged while the end stands.
  assert.match(tail, /const \{ error: endError \} = await db\.rpc\('end_coaching_for_subscription'/);
  assert.match(tail, /if \(endError\) \{[\s\S]{0,300}return json\(\{[\s\S]*?\}, 500\)/);
  assert.ok(!src.includes(".from('notifications').insert("), 'no separate notice insert anywhere in cancel-subscription');
});
