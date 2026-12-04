// R3-14 (architecture review): the weekly check-in reminder sweep, as plain ESM so
// node --test can exercise it with a fake client (supabase/tests/functions/scheduled_jobs.test.mjs).
//
// The targets, the one-per-client-per-week dedup and the in-app notice are ONE database statement
// (migration 244, enqueue_weekly_checkin_reminders): no 1000-row page cap, one reminder per client
// however many coaches it has, and a retry or a second run in the same week claims nothing. This
// module only (1) computes the week, (2) calls that statement and FAILS CLOSED on any error -- a
// failed read can never turn into "nobody checked in, remind everyone" -- and (3) e-mails exactly
// the recipients the statement newly notified.

/** Monday 00:00 UTC of the week containing `now`, as YYYY-MM-DD. */
export function weekStartUtc(now = new Date()) {
  const d = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()));
  d.setUTCDate(d.getUTCDate() - ((d.getUTCDay() + 6) % 7));
  return d.toISOString().slice(0, 10);
}

/** Claim this week's reminders. Throws on any database error or malformed answer. */
export async function enqueueReminders(db, weekStart) {
  const { data, error } = await db.rpc('enqueue_weekly_checkin_reminders', { p_week_start: weekStart });
  if (error) {
    throw new Error(`enqueue_weekly_checkin_reminders failed: ${error.message ?? String(error)}`);
  }
  if (!data || typeof data !== 'object' || !Array.isArray(data.recipients)) {
    throw new Error('enqueue_weekly_checkin_reminders returned no recipient list');
  }
  return data;
}

const escapeHtml = (s) => String(s).replace(/[&<>"']/g, (c) => (
  { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

/** The reminder e-mail (same copy as before 244; the name is now HTML-escaped). */
export function reminderEmail(email, firstName) {
  const name = escapeHtml(firstName || 'there');
  return {
    from: '12 Circle Fitness <onboarding@resend.dev>',
    to: [email],
    subject: '⏰ Weekly Check-In Reminder',
    html: `
              <div style="font-family:sans-serif;max-width:520px;margin:0 auto;background:#0E0B16;color:#E5E2E3;padding:32px;border-radius:12px;">
                <h2 style="color:#DDB7FF;margin:0 0 8px">Time for your weekly check-in!</h2>
                <p style="color:#CFC2D6;margin:0 0 20px">Hi ${name},</p>
                <p style="color:#CFC2D6;">
                  It's Sunday — your coach is waiting for your weekly update. Complete your check-in to
                  track your progress, earn your 12 Circle points, and keep your streak going!
                </p>
                <div style="margin:28px 0;padding:20px;background:#1A1020;border-radius:8px;border-left:3px solid #A855F7;">
                  <p style="margin:0;color:#CFC2D6;font-size:14px;">Open the 12 Circle app and tap <strong style="color:#DDB7FF">Daily Check-In</strong> to get started.</p>
                </div>
                <p style="color:#4B444F;font-size:12px;margin:0;">12 Circle Fitness · Automated reminder sent every Sunday.</p>
              </div>
            `,
  };
}

/** E-mail the newly notified recipients. Never throws; returns counts. */
export async function sendReminderEmails(fetchFn, apiKey, recipients) {
  if (!apiKey) return { sent: 0, failed: 0, skipped: recipients.length };
  const withEmail = recipients.filter((r) => r && typeof r.email === 'string' && r.email.includes('@'));
  const results = await Promise.allSettled(withEmail.map((r) =>
    fetchFn('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(reminderEmail(r.email, r.first_name)),
    }).then((res) => res.ok)));
  const sent = results.filter((x) => x.status === 'fulfilled' && x.value === true).length;
  return { sent, failed: withEmail.length - sent, skipped: recipients.length - withEmail.length };
}

/**
 * The whole sweep. { ok: true, ... } or { ok: false, status: 500, error } -- on failure no e-mail
 * is sent and the database statement has rolled back, so a retry starts clean.
 */
export async function runReminderSweep({ db, fetchFn, apiKey, now = new Date() }) {
  const weekStart = weekStartUtc(now);
  let plan;
  try {
    plan = await enqueueReminders(db, weekStart);
  } catch (e) {
    return { ok: false, status: 500, error: 'reminder_sweep_failed', detail: String(e?.message ?? e) };
  }
  const emails = await sendReminderEmails(fetchFn, apiKey, plan.recipients);
  return { ok: true, week_start: weekStart, reminded: plan.recipients.length, emails };
}
