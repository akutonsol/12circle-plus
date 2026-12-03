// stripe-webhook activation rule (security closure phase 3, migration 203).
//   node --test supabase/tests/functions/activation_gate.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';
import { activationDecision, activatePaidRelationship } from '../../functions/stripe-webhook/activation_gate.mjs';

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

// Independent review F, F5: the earlier wiring tests read index.ts as text, and five mutants of
// its read/decide/write code turned the gate off with every test green. Read, decide and write
// now live in activatePaidRelationship and are exercised against a fake client below.
function fakeDb({ row = null, readError = null, writeError = null } = {}) {
  const calls = { from: [], select: [], eq: [], upserts: [] };
  const db = {
    from(table) {
      calls.from.push(table);
      return {
        select(cols) { calls.select.push(cols); return this; },
        eq(col, val) { calls.eq.push([col, val]); return this; },
        maybeSingle() { return Promise.resolve({ data: row, error: readError }); },
        upsert(values, opts) { calls.upserts.push({ table, values, opts }); return Promise.resolve({ error: writeError }); },
      };
    },
  };
  return { db, calls };
}
const quiet = { warn() {} };
const ENDED = { status: 'cancelled', cancelled_at: '2026-12-02T10:00:00Z' };

test('module: a purchase from before the end writes nothing', async () => {
  const { db, calls } = fakeDb({ row: ENDED });
  const d = await activatePaidRelationship(db, 'client-1', 'coach-1', t('2026-12-01T09:00:00Z'), quiet);
  assert.equal(d.activate, false);
  assert.equal(calls.upserts.length, 0, 'no activation write when the gate refuses');
});

test('module: the read is for THIS client and coach, and asks for cancelled_at', async () => {
  const { db, calls } = fakeDb({ row: ENDED });
  await activatePaidRelationship(db, 'client-1', 'coach-1', t('2026-12-01T09:00:00Z'), quiet);
  assert.deepEqual(calls.eq, [['client_id', 'client-1'], ['coach_id', 'coach-1']]);
  assert.match(calls.select[0], /\bcancelled_at\b/);
  assert.match(calls.select[0], /\bstatus\b/);
});

test('module: a failed read throws and writes nothing (never treated as "no relationship")', async () => {
  const { db, calls } = fakeDb({ readError: { message: 'boom' } });
  await assert.rejects(activatePaidRelationship(db, 'client-1', 'coach-1', t('2026-12-03T09:00:00Z'), quiet), /read relationship failed: boom/);
  assert.equal(calls.upserts.length, 0);
});

test('module: an allowed purchase activates exactly this pair, keyed on (client_id, coach_id)', async () => {
  const { db, calls } = fakeDb({ row: ENDED });
  const d = await activatePaidRelationship(db, 'client-1', 'coach-1', t('2026-12-03T09:00:00Z'), quiet);
  assert.equal(d.activate, true);
  assert.deepEqual(calls.upserts, [{
    table: 'coach_client_relationships',
    values: { client_id: 'client-1', coach_id: 'coach-1', status: 'active' },
    opts: { onConflict: 'client_id,coach_id' },
  }]);
});

test('module: a failed activation write throws', async () => {
  const { db } = fakeDb({ row: null, writeError: { message: 'denied' } });
  await assert.rejects(activatePaidRelationship(db, 'client-1', 'coach-1', t('2026-12-03T09:00:00Z'), quiet), /activate relationship failed: denied/);
});

test('wiring: index.ts activates only through the tested module', () => {
  const src = readFileSync(INDEX, 'utf8');
  const fn = src.slice(src.indexOf('async function activateRelationship'));
  const body = fn.slice(0, fn.indexOf('\n}\n'));
  assert.match(body, /await activatePaidRelationship\(db, clientId, coachId, purchasedAt\);/);
  // No other write to coach_client_relationships in index.ts may set it active (review F, M3).
  const writes = src.split(".from('coach_client_relationships')").slice(1).map((rest) => rest.slice(0, rest.indexOf(';')));
  // (A filter such as .eq('status', 'active') is fine; setting status to 'active' is not.)
  for (const w of writes) assert.doesNotMatch(w, /status\s*:\s*['"]active['"]/, w);
});

test("wiring: every activation passes Stripe's own session.created, never the current time", () => {
  const src = readFileSync(INDEX, 'utf8');
  const calls = [...src.matchAll(/activateRelationship\(([^)]*)\)/g)].map((m) => m[1]).filter((a) => !a.includes(':'));
  assert.ok(calls.length >= 1, 'call sites found');
  for (const args of calls) assert.match(args, /session\.created\s*$/, args);
});
