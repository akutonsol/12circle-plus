// DD-B5e — send-invite-email mails only an invite the caller already wrote, as a
// coach or admin, and escapes the caller's name in the HTML.
//
//   node --test supabase/tests/functions/invite_gate.test.mjs
//
// Fakes only: no network, no environment, no real secret.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';

import { authorizeInvite, escapeHtml, headerText } from '../../functions/send-invite-email/invite_gate.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const INDEX = resolve(here, '../../functions/send-invite-email/index.ts');
const yes = async () => true;
const no = async () => false;
const base = { email: 'v@example.test', token: 'tok', clientInviteExists: yes, teamInviteExists: yes };

test('THE defect: a client (not a coach) is refused even with a matching row', async () => {
  for (const role of ['client', 'vendor', 'content_manager', null, undefined]) {
    const r = await authorizeInvite({ ...base, role, type: 'client' });
    assert.deepEqual(r, { ok: false, status: 403, error: 'invite not found' }, String(role));
  }
});

test('a coach cannot mail an address they have no pending invite for', async () => {
  const r = await authorizeInvite({ ...base, role: 'coach', type: 'client', clientInviteExists: no });
  assert.equal(r.ok, false);
  assert.equal(r.status, 403);
});

test('a client invite needs its token', async () => {
  const r = await authorizeInvite({ ...base, role: 'coach', type: 'client', token: undefined });
  assert.equal(r.status, 403);
});

test('team invites need an unaccepted team invite row', async () => {
  assert.equal((await authorizeInvite({ ...base, role: 'coach', type: 'team', teamInviteExists: no })).status, 403);
  assert.deepEqual(await authorizeInvite({ ...base, role: 'coach', type: 'team' }), { ok: true });
});

test('control: the app\'s own flows pass (coach or admin with the row it just inserted)', async () => {
  assert.deepEqual(await authorizeInvite({ ...base, role: 'coach', type: 'client' }), { ok: true });
  assert.deepEqual(await authorizeInvite({ ...base, role: 'admin', type: 'client' }), { ok: true });
});

test('missing email is 400; unknown type is 400', async () => {
  assert.equal((await authorizeInvite({ ...base, role: 'coach', type: 'client', email: '' })).status, 400);
  assert.equal((await authorizeInvite({ ...base, role: 'coach', type: 'other' })).status, 400);
});

test('escapeHtml neutralises markup in a profile name', () => {
  assert.equal(escapeHtml('<a href="x">Ann</a> & \'Co\''),
    '&lt;a href=&quot;x&quot;&gt;Ann&lt;/a&gt; &amp; &#39;Co&#39;');
  assert.equal(escapeHtml(null), '');
});

test('wiring: index.ts gates before sending and escapes the HTML name', () => {
  const src = readFileSync(INDEX, 'utf8');
  const gate = src.indexOf('await authorizeInvite(');
  const send = src.indexOf("fetch('https://api.resend.com/emails'");
  assert.ok(gate > 0 && send > gate, 'the gate runs before the email is sent');
  assert.match(src, /if \(!gate\.ok\) return json\(\{ error: gate\.error \}, gate\.status\);/);
  assert.match(src, /const coachName = escapeHtml\(coachNameText\);/);
  assert.doesNotMatch(src, /\$\{coachNameText\}[^`]*<\//, 'the raw name never enters the HTML');
});

test('headerText: no CR/LF or control characters reach the subject, and it is capped', () => {
  assert.equal(headerText('Ann\r\nBcc: victim@example.test'), 'Ann Bcc: victim@example.test');
  assert.equal(headerText('a\u0000b\tc\u007fd'), 'a b c d');
  assert.equal(headerText('x'.repeat(200)).length, 80);
  assert.equal(headerText(null), '');
});

test('wiring: the subject uses the header-safe name; expired invites are not mailed', () => {
  const src = readFileSync(INDEX, 'utf8');
  assert.match(src, /const subjectName = headerText\(coachNameText\)/);
  assert.doesNotMatch(src, /`\$\{coachNameText\} invited you/, 'the raw name never enters the subject');
  const q = src.slice(src.indexOf("from('coach_invites')"), src.indexOf('teamInviteExists:'));
  assert.match(q, /\.eq\('status', 'pending'\)/);
  assert.match(q, /expires_at\.is\.null,expires_at\.gt\./, 'the client-invite lookup excludes expired rows');
});
