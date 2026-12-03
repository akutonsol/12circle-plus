// RV4-1 / OD-43 — bind-exercise-media copies only the caller's own exercise media into the
// server-only published/ namespace, at the version it read, and never leaves an unregistered copy.
//
//   node --test supabase/tests/functions/bind_exercise_media.test.mjs
//
// Fakes only: no network, no environment, no real secret.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';

import { bindExerciseMedia, sourceFile, copyName } from '../../functions/bind-exercise-media/bind_gate.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const INDEX = resolve(here, '../../functions/bind-exercise-media/index.ts');
const CONFIG = resolve(here, '../../config.toml');
const ID = '0a2b0000-0000-4000-8000-0000000000f2';
const OTHER = '0a2b0000-0000-4000-8000-0000000000f3';
const SRC = `exercises/${ID}/image-1700000000000.jpg`;

function fakes(over = {}) {
  const calls = [];
  const objects = new Map([[SRC, 'v1']]);
  const deps = {
    canWrite: async (n) => { calls.push(['canWrite', n]); return true; },
    versionOf: async (n) => { calls.push(['versionOf', n]); return objects.get(n) ?? null; },
    copy: async (a, b) => { calls.push(['copy', a, b]); objects.set(b, 'copy'); },
    register: async (...a) => { calls.push(['register', ...a]); },
    remove: async (n) => { calls.push(['remove', n]); objects.delete(n); },
    ...over,
  };
  return { deps, calls, objects };
}

test('the happy path: copy to published/<id>/<version read first>/<file>, register, return the name', async () => {
  const { deps, calls } = fakes();
  const r = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source: SRC }, deps);
  const dest = `published/${ID}/v1/image-1700000000000.jpg`;
  assert.deepEqual(r, { ok: true, status: 200, name: dest });
  assert.deepEqual(calls.find((c) => c[0] === 'copy'), ['copy', SRC, dest]);
  assert.deepEqual(calls.find((c) => c[0] === 'register'), ['register', ID, SRC, 'v1', dest, 'u1']);
  // the version is read BEFORE the copy
  assert.ok(calls.findIndex((c) => c[0] === 'versionOf' && c[1] === SRC) < calls.findIndex((c) => c[0] === 'copy'));
});

test('signed out: refused before anything is read', async () => {
  const { deps, calls } = fakes();
  const r = await bindExerciseMedia({ userId: null, exerciseId: ID, source: SRC }, deps);
  assert.equal(r.status, 401);
  assert.equal(calls.length, 0);
});

test('only the exercise\'s OWN exercises/<id>/<file> object can be bound', async () => {
  for (const source of [
    `exercises/${OTHER}/image.jpg`, `exercises/${ID}/sub/image.jpg`, `exercises/${ID}/%2e%2e/x.jpg`,
    `exercises/${ID}/../${OTHER}/x.jpg`, `published/${ID}/v1/image.jpg`, `avatars/${ID}/a.jpg`,
    `exercises/${ID}/`, `exercises/${ID}/.hidden`, ` exercises/${ID}/a.jpg`, null, 42,
  ]) {
    const { deps, calls } = fakes();
    const r = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source }, deps);
    assert.equal(r.status, 400, String(source));
    assert.equal(calls.length, 0, String(source));
  }
  const { deps } = fakes();
  const r = await bindExerciseMedia({ userId: 'u1', exerciseId: 'not-a-uuid', source: 'exercises/not-a-uuid/a.jpg' }, deps);
  assert.equal(r.status, 400);
});

test('a caller who may not write the source is refused, and nothing is copied', async () => {
  const { deps, calls } = fakes({ canWrite: async () => false });
  const r = await bindExerciseMedia({ userId: 'u2', exerciseId: ID, source: SRC }, deps);
  assert.equal(r.status, 403);
  assert.ok(!calls.some((c) => c[0] === 'copy' || c[0] === 'register'));
});

test('no such object: 404, nothing copied', async () => {
  const { deps, calls, objects } = fakes();
  objects.clear();
  const r = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source: SRC }, deps);
  assert.equal(r.status, 404);
  assert.ok(!calls.some((c) => c[0] === 'copy'));
});

test('TOCTOU: the source changed around the copy -> registration refused, the copy is removed again', async () => {
  const { deps, calls, objects } = fakes({ register: async () => { throw new Error('55000'); } });
  const r = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source: SRC }, deps);
  const dest = `published/${ID}/v1/image-1700000000000.jpg`;
  assert.equal(r.status, 409);
  assert.ok(calls.some((c) => c[0] === 'remove' && c[1] === dest));
  assert.equal(objects.has(dest), false);
});

test('a retry over an existing copy does not copy again, and a refused retry never deletes a copy it did not make', async () => {
  const dest = `published/${ID}/v1/image-1700000000000.jpg`;
  const a = fakes();
  a.objects.set(dest, 'earlier');
  const ok = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source: SRC }, a.deps);
  assert.equal(ok.status, 200);
  assert.ok(!a.calls.some((c) => c[0] === 'copy'));
  const b = fakes({ register: async () => { throw new Error('55000'); } });
  b.objects.set(dest, 'earlier');
  const refused = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source: SRC }, b.deps);
  assert.equal(refused.status, 409);
  assert.ok(!b.calls.some((c) => c[0] === 'remove'));
});

test('a version that is not a plain token is never put in a name', async () => {
  const { deps, calls, objects } = fakes();
  objects.set(SRC, '../../x');
  const r = await bindExerciseMedia({ userId: 'u1', exerciseId: ID, source: SRC }, deps);
  assert.equal(r.status, 409);
  assert.ok(!calls.some((c) => c[0] === 'copy'));
  assert.equal(copyName(ID, 'v/1', 'a.jpg'), null);
  assert.equal(sourceFile(ID, `exercises/${ID}/a.jpg`), 'a.jpg');
});

test('wiring: write permission is asked AS THE CALLER; version, copy, register and remove as the service role', () => {
  const src = readFileSync(INDEX, 'utf8');
  assert.match(src, /userDb\.rpc\('can_write_exercise_media'/);
  assert.doesNotMatch(src, /admin\.rpc\('can_write_exercise_media'/);
  assert.match(src, /admin\.rpc\('exercise_media_object_version'/);
  assert.match(src, /admin\.rpc\('register_exercise_media_copy'/);
  assert.match(src, /admin\.storage\.from\(BUCKET\)\.copy\(/);
  assert.doesNotMatch(src, /from\('custom_exercises'\)/, 'the function never writes the exercise row');
  const cfg = readFileSync(CONFIG, 'utf8');
  assert.match(cfg, /\[functions\.bind-exercise-media\]\s*\nverify_jwt = true/);
});
