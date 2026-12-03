// stripe-webhook activation rule (security closure phase 3, migration 203).
//   node --test supabase/tests/functions/activation_gate.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';
import { activationDecision } from '../../functions/stripe-webhook/activation_gate.mjs';

const INDEX = resolve(dirname(fileURLToPath(import.meta.url)), '../../functions/stripe-webhook/index.ts');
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

test('wiring: index.ts decides through the gate before any upsert', () => {
  const src = readFileSync(INDEX, 'utf8');
  const at = src.indexOf('const decision = activationDecision(rel, purchasedAt);');
  const up = src.indexOf("status: 'active',\n  }, { onConflict: 'client_id,coach_id' })");
  assert.ok(at > 0 && up > at, 'the gate runs before the activation upsert');
  assert.match(src, /if \(!decision\.activate\)/);
});

// Independent review E, E7: two mutants turned the gate off with every test above still green.
test('wiring: the relationship read includes cancelled_at (without it the gate always activates)', () => {
  const src = readFileSync(INDEX, 'utf8');
  const fn = src.slice(src.indexOf('async function activateRelationship'));
  assert.match(fn.slice(0, 600), /\.select\('status, cancelled_at'\)/);
});

test("wiring: every activation passes Stripe's own session.created, never the current time", () => {
  const src = readFileSync(INDEX, 'utf8');
  const calls = [...src.matchAll(/activateRelationship\(([^)]*)\)/g)].map((m) => m[1]).filter((a) => !a.includes(':'));
  assert.ok(calls.length >= 1, 'call sites found');
  for (const args of calls) assert.match(args, /session\.created\s*$/, args);
});
