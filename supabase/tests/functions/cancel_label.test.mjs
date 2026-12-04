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

const relUpdate = () => {
  const at = src.search(/db\.from\('coach_client_relationships'\)/);
  assert.ok(at >= 0, 'the relationship write must exist');
  return src.slice(at, src.indexOf(';', at));
};

test('the ownership check precedes the relationship write (the label is the caller\'s own end)', () => {
  const own = src.search(/if \(sub\.user_id !== user\.id\) return json\(\{ error: 'Forbidden' \}, 403\)/);
  assert.ok(own >= 0 && own < src.search(/db\.from\('coach_client_relationships'\)/));
});

test("a client-initiated end is labelled cancelled_by 'client', not left to the server's 'system'", () => {
  assert.match(relUpdate(), /\.update\(\{\s*status:\s*'cancelled',\s*cancelled_by:\s*'client'\s*\}\)/);
});

test('an already-ended relationship is not relabelled (status filter)', () => {
  assert.match(relUpdate(), /\.neq\(\s*'status'\s*,\s*'cancelled'\s*\)/);
});

test('no cancellation reason is invented (OD-28 / owner territory)', () => {
  assert.doesNotMatch(relUpdate(), /cancel_reason/);
});
