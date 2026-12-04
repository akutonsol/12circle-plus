// R3-14 (architecture review) — the scheduled jobs are bounded, fail closed and do each thing once.
//
//   node --test supabase/tests/functions/scheduled_jobs.test.mjs
//
// Fake clients and fake keys only: no network, no environment, no real secret. The database half
// (enqueue_weekly_checkin_reminders, notify_once, ai_insights_one_per_day, ai_cron_targets) is
// supabase/tests/local/scheduled_jobs_223_replay.sql.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';

import {
  weekStartUtc, enqueueReminders, sendReminderEmails, runReminderSweep, reminderEmail,
} from '../../functions/send-checkin-reminder/reminders.mjs';
import { persistResult, accountabilityKey } from '../../functions/ai-coaching-engine/persist.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const read = (p) => readFileSync(resolve(here, p), 'utf8');
// Code only: drop // and /* */ comments so a commented-out call cannot satisfy a source check.
const code = (s) => s.replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/(^|[^:'"`])\/\/.*$/gm, '$1');

// ── fakes ──────────────────────────────────────────────────────────────────────────────────
function fakeDb({ rpc = {}, failTable = null } = {}) {
  const calls = [];
  const builder = (table) => {
    const rec = { table, op: null, row: null, opts: null, filters: [] };
    calls.push(rec);
    const result = () => (failTable === table ? { error: { message: `${table} write refused` } } : { error: null });
    const chain = {
      insert(row) { rec.op = 'insert'; rec.row = row; return chain; },
      upsert(row, opts) { rec.op = 'upsert'; rec.row = row; rec.opts = opts ?? null; return chain; },
      delete() { rec.op = 'delete'; return chain; },
      update(row) { rec.op = 'update'; rec.row = row; return chain; },
      select() { rec.op = rec.op ?? 'select'; return chain; },
      eq(c, v) { rec.filters.push([c, v]); return chain; },
      then(res, rej) { return Promise.resolve(result()).then(res, rej); },
    };
    return chain;
  };
  return {
    calls,
    from: builder,
    rpc: async (fn, args) => {
      calls.push({ rpc: fn, args });
      const r = rpc[fn];
      if (typeof r === 'function') return r(args);
      return r ?? { data: null, error: { message: `unexpected rpc ${fn}` } };
    },
  };
}
const okFetch = () => {
  const sent = [];
  const fn = async (url, init) => { sent.push({ url, body: JSON.parse(init.body) }); return { ok: true }; };
  fn.sent = sent;
  return fn;
};

// ── send-checkin-reminder ─────────────────────────────────────────────────────────────────
test('weekStartUtc is the Monday (UTC) of the week; the Sunday 09:00 cron gets the Monday six days before', () => {
  assert.equal(weekStartUtc(new Date('2026-12-06T09:00:00Z')), '2026-11-30');   // Sunday
  assert.equal(weekStartUtc(new Date('2026-11-30T00:00:00Z')), '2026-11-30');   // Monday 00:00
  assert.equal(weekStartUtc(new Date('2026-12-02T23:59:59Z')), '2026-11-30');   // Wednesday
});

test('a failed database read FAILS CLOSED: nobody is e-mailed, the sweep answers 500 (never "remind everyone")', async () => {
  const db = fakeDb({ rpc: { enqueue_weekly_checkin_reminders: { data: null, error: { message: 'connection reset' } } } });
  const fetchFn = okFetch();
  const r = await runReminderSweep({ db, fetchFn, apiKey: 're_fake', now: new Date('2026-12-06T09:00:00Z') });
  assert.equal(r.ok, false);
  assert.equal(r.status, 500);
  assert.equal(fetchFn.sent.length, 0, 'no e-mail may be sent when the read failed');
  assert.equal(db.calls.filter((c) => c.table).length, 0, 'no table is touched outside the one statement');
});

test('an error answer fails closed even when it carries data', async () => {
  const db = fakeDb({ rpc: { enqueue_weekly_checkin_reminders: {
    data: { recipients: [{ id: 'a', email: 'a@example.test' }] }, error: { message: 'statement timeout' } } } });
  const fetchFn = okFetch();
  const r = await runReminderSweep({ db, fetchFn, apiKey: 're_fake' });
  assert.equal(r.ok, false);
  assert.equal(fetchFn.sent.length, 0);
});

test('a malformed answer also fails closed', async () => {
  for (const data of [null, {}, { recipients: 'all' }]) {
    const db = fakeDb({ rpc: { enqueue_weekly_checkin_reminders: { data, error: null } } });
    await assert.rejects(() => enqueueReminders(db, '2026-11-30'));
  }
});

test('the sweep is ONE server statement keyed by the week; only its newly notified recipients are e-mailed', async () => {
  const recipients = [
    { id: 'a', first_name: 'Ann', email: 'ann@example.test' },
    { id: 'b', first_name: null, email: null },              // no e-mail address: in-app only
  ];
  const db = fakeDb({ rpc: { enqueue_weekly_checkin_reminders: (args) => {
    assert.deepEqual(args, { p_week_start: '2026-11-30' });
    return { data: { week_start: '2026-11-30', notified: 2, recipients }, error: null };
  } } });
  const fetchFn = okFetch();
  const r = await runReminderSweep({ db, fetchFn, apiKey: 're_fake', now: new Date('2026-12-06T09:00:00Z') });
  assert.equal(r.ok, true);
  assert.equal(r.reminded, 2);
  assert.deepEqual(r.emails, { sent: 1, failed: 0, skipped: 1 });
  assert.equal(fetchFn.sent.length, 1);
  assert.deepEqual(fetchFn.sent[0].body.to, ['ann@example.test']);
  assert.equal(db.calls.length, 1, 'exactly one database call');
});

test('a retry in the same week (the statement claims nothing) sends nothing', async () => {
  const db = fakeDb({ rpc: { enqueue_weekly_checkin_reminders: { data: { notified: 0, recipients: [] }, error: null } } });
  const fetchFn = okFetch();
  const r = await runReminderSweep({ db, fetchFn, apiKey: 're_fake' });
  assert.equal(r.ok, true);
  assert.equal(r.reminded, 0);
  assert.equal(fetchFn.sent.length, 0);
});

test('no e-mail key configured: in-app only, no fetch', async () => {
  const fetchFn = okFetch();
  const r = await sendReminderEmails(fetchFn, '', [{ id: 'a', email: 'a@example.test' }]);
  assert.deepEqual(r, { sent: 0, failed: 0, skipped: 1 });
  assert.equal(fetchFn.sent.length, 0);
});

test('a failed e-mail is counted, never thrown', async () => {
  const r = await sendReminderEmails(async () => { throw new Error('down'); }, 're_fake',
    [{ id: 'a', email: 'a@example.test' }]);
  assert.deepEqual(r, { sent: 0, failed: 1, skipped: 0 });
});

test('the recipient name is HTML-escaped in the e-mail', () => {
  assert.ok(!reminderEmail('a@example.test', '<img src=x>').html.includes('<img src=x>'));
});

test('index.ts no longer reads the relationships / check-ins itself (the capped, unchecked path) and runs the sweep', () => {
  const src = code(read('../../functions/send-checkin-reminder/index.ts'));
  assert.ok(!/from\(\s*['"]coach_client_relationships['"]/.test(src), 'no direct relationship read (1000-row cap)');
  assert.ok(!/from\(\s*['"]weekly_checkins['"]/.test(src), 'no direct check-in read');
  assert.ok(!/from\(\s*['"]notifications['"]/.test(src), 'no notification insert outside the dedup statement');
  assert.match(src, /runReminderSweep\s*\(\s*\{\s*db\s*,/);
  assert.match(src, /if\s*\(\s*!\s*result\.ok\s*\)/, 'a failed sweep must return before answering 200');
});

// ── ai-coaching-engine ─────────────────────────────────────────────────────────────────────
const conf = { score: 70, reasons: ['goal set'] };
const base = { uid: 'u1', today: '2026-12-03', conf, nutritionTargets: null, log: { error() {} } };

for (const [type, stored] of [['daily_insight', 'daily_insight'], ['accountability', 'accountability'],
                              ['meal_suggestion', 'meal_suggestion'], ['risk_assessment', 'risk'],
                              ['progress_insight', 'progress']]) {
  test(`${type}: one row per (user, type, day) -- an UPSERT on the unique key, never delete-then-insert`, async () => {
    const db = fakeDb({ rpc: { notify_once: { data: true, error: null } } });
    await persistResult(db, { ...base, type, out: { title: 'T', body: 'B', summary: 'S', meals: [] } });
    const writes = db.calls.filter((c) => c.table === 'ai_insights');
    assert.equal(writes.length, 1, 'exactly one ai_insights write');
    assert.equal(writes[0].op, 'upsert');
    assert.deepEqual(writes[0].opts, { onConflict: 'user_id,type,for_date' });
    assert.equal(writes[0].row.type, stored);
    assert.equal(writes[0].row.for_date, '2026-12-03');
    assert.ok(!db.calls.some((c) => c.table === 'ai_insights' && c.op === 'delete'));
  });
}

test('accountability: the nudge goes through notify_once with a per-user-per-day key (no direct notification insert)', async () => {
  const db = fakeDb({ rpc: { notify_once: { data: true, error: null } } });
  const r = await persistResult(db, { ...base, type: 'accountability', out: { title: 'T', body: 'B' } });
  assert.equal(r.notified, true);
  const call = db.calls.find((c) => c.rpc === 'notify_once');
  assert.equal(call.args.p_dedup_key, accountabilityKey('u1', '2026-12-03'));
  assert.equal(call.args.p_dedup_key, 'ai_accountability:u1:2026-12-03');
  assert.equal(call.args.p_recipient, 'u1');
  assert.ok(!db.calls.some((c) => c.table === 'notifications'), 'no notification insert on every call');
});

test('accountability: a second call the same day sends no second notice (notify_once answers false)', async () => {
  const db = fakeDb({ rpc: { notify_once: { data: false, error: null } } });
  const r = await persistResult(db, { ...base, type: 'accountability', out: { title: 'T', body: 'B' } });
  assert.equal(r.notified, false);
});

test('accountability: a failed nudge is logged, not fatal (best-effort, as before)', async () => {
  const db = fakeDb({ rpc: { notify_once: { data: null, error: { message: 'boom' } } } });
  const r = await persistResult(db, { ...base, type: 'accountability', out: { title: 'T', body: 'B' } });
  assert.equal(r.notified, false);
});

test('a failed persistence write throws (the handler answers 500), it is no longer ignored', async () => {
  for (const [type, table] of [['daily_insight', 'ai_insights'], ['weekly_review', 'ai_reviews'],
                               ['goal_prediction', 'ai_goal_predictions']]) {
    const db = fakeDb({ failTable: table });
    await assert.rejects(() => persistResult(db, { ...base, type, out: { title: 'T' } }), new RegExp(`${table} write refused`));
  }
});

test('index.ts persists only through persistResult (no raw ai_insights / notifications writes left)', () => {
  const src = code(read('../../functions/ai-coaching-engine/index.ts'));
  assert.ok(!/from\(\s*['"]ai_insights['"]\s*\)\s*\.\s*(delete|insert)/.test(src));
  assert.ok(!/from\(\s*['"]notifications['"]/.test(src));
  assert.match(src, /await\s+persistResult\s*\(\s*db\s*,/);
});
