// R3-5 (architecture review) — cancel-subscription records a client-initiated end as the client's.
//
//   node --test supabase/tests/functions/cancel_label.test.mjs
//
// Source-level: cancel-subscription runs on the service path (auth.uid() NULL), where 203's
// enforce_relationship_transitions keeps the label the writer supplies and otherwise stamps
// 'system'. The request is the subscription owner's own (sub.user_id === user.id), so the end is
// labelled 'client', and an already-ended row is excluded so another party's label is never
// overwritten. No file system access beyond reading the function source.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const src = readFileSync(resolve(here, '../../functions/cancel-subscription/index.ts'), 'utf8')
  .split('\n').filter((l) => !l.trimStart().startsWith('//')).join('\n');

// Phase 6 (R2-9, migration 245): the relationship write moved into end_coaching_for_subscription so
// that the end and the coach's notice are one transaction. cancel-subscription calls it with
// p_by 'client'; the 'client' branch of the SQL function carries the same rules these tests pinned
// (moved pin, disclosed in the Phase 6 report). Its behaviour is proved by
// supabase/tests/local/payment_lifecycle_245_replay.sql (E04-E07).
const mig = readFileSync(resolve(here, '../../migrations/245_payment_lifecycle_integrity.sql'), 'utf8')
  .split('\n').filter((l) => !l.trimStart().startsWith('--')).join('\n');
const call = () => {
  const at = src.search(/db\.rpc\('end_coaching_for_subscription'/);
  assert.ok(at >= 0, 'the relationship end must exist');
  return src.slice(at, src.indexOf(');', at));
};
const clientBranch = () => {
  const fn = mig.slice(mig.indexOf('FUNCTION public.end_coaching_for_subscription'));
  const at = fn.indexOf("ELSE\n");
  assert.ok(at >= 0, 'the client branch must exist');
  return fn.slice(at, fn.indexOf('END IF;', at));
};

test('the ownership check precedes the relationship end (the label is the caller\'s own end)', () => {
  const own = src.search(/if \(sub\.user_id !== user\.id\) return json\(\{ error: 'Forbidden' \}, 403\)/);
  assert.ok(own >= 0 && own < src.search(/db\.rpc\('end_coaching_for_subscription'/));
  assert.match(call(), /p_by:\s*'client'/);
});

test("a client-initiated end is labelled cancelled_by 'client', not left to the server's 'system'", () => {
  assert.match(clientBranch(), /SET status = 'cancelled', cancelled_by = 'client'/);
});

test('an already-ended relationship is not relabelled (status filter)', () => {
  // WP1 review W1-9 tightened the filter to live rows only (active / pending): an ended, rejected or
  // suspended row is left alone. Still excludes 'cancelled', as the original pin required.
  const m = clientBranch().match(/status IN \(([^)]*)\)/);
  assert.ok(m, 'the client branch filters on a status list');
  assert.deepEqual(m[1].split(',').map((x) => x.trim()).sort(), ["'active'", "'pending'"]);
});

test('no cancellation reason is invented (OD-28 / owner territory)', () => {
  assert.doesNotMatch(clientBranch(), /cancel_reason/);
});
