// AI-generated exercise content is never approved by the machine that wrote it.
//
//   node --test supabase/tests/functions/
//
// Source-reading test (no network, no credential): enrich-exercise-content must
// write AI text as 'under_review' only. Migration 221 (custom_exercises_review_gate)
// refuses 'approved'/'published' from the service role, so a function that still
// auto-approved would fail its writes instead of approving -- this keeps the two in step.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const src = readFileSync(new URL('../../functions/enrich-exercise-content/index.ts', import.meta.url), 'utf8');
const code = src.split('\n').filter((l) => !l.trim().startsWith('//')).join('\n');

test('AI content is queued for a human, whatever its confidence', () => {
  assert.match(code, /const contentStatus = 'under_review';/);
  assert.doesNotMatch(code, /confidence\s*>\s*\d+\s*\?\s*'approved'/, 'no confidence threshold approves');
  assert.doesNotMatch(code, /content_status:\s*'(approved|published)'/);
  assert.doesNotMatch(code, /human_reviewed\s*:/, 'the function never marks content human-reviewed');
});

test('the database gate the function relies on exists in 221', () => {
  const m = readFileSync(new URL('../../migrations/221_exercise_content_review.sql', import.meta.url), 'utf8');
  assert.match(m, /CREATE TRIGGER custom_exercises_review_gate/);
  assert.match(m, /IF current_user NOT IN \('authenticated', 'anon', 'service_role'\) THEN/);
});
