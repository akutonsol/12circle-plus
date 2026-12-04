// UC16 — Sunday check-in reminder automation
// Deploy and schedule with: supabase functions deploy send-checkin-reminder
// Add pg_cron job: SELECT cron.schedule('weekly-checkin-reminder', '0 9 * * 0', $$
//   SELECT net.http_post(url := '<PROJECT_URL>/functions/v1/send-checkin-reminder',
//     headers := '{"Authorization": "Bearer <SERVICE_ROLE_KEY>"}'::jsonb, body := '{}'::jsonb);
// $$);

import { serve } from 'https://deno.land/std@0.168.0/http/server.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { authorizeServiceCaller, refusalResponse } from './service_caller.mjs';
import { runReminderSweep } from './reminders.mjs';

const RESEND_API_KEY       = Deno.env.get('RESEND_API_KEY') ?? '';
const SUPABASE_URL         = Deno.env.get('SUPABASE_URL') ?? '';
const SUPABASE_SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';

serve(async (req) => {
  // P0-SEC-1 / EDGE-2: only the service role (the pg_cron job above) may run
  // the sweep. verify_jwt = true admits any signed-in user's JWT and the
  // legacy anon key, so the bearer is checked here, before any client is
  // built, any row is read or written, or any email is sent.
  const caller = await authorizeServiceCaller(req, SUPABASE_SERVICE_KEY);
  if (!caller.ok) return refusalResponse(caller);

  const db = createClient(SUPABASE_URL, SUPABASE_SERVICE_KEY);

  // R3-14 (migration 223): targets, one-reminder-per-client-per-week dedup and the in-app notice
  // are one database statement (no 1000-row cap, idempotent on retry). Any read error fails the
  // whole sweep closed -- nobody is reminded and the caller sees 500 -- instead of turning a
  // failed read into "nobody checked in". E-mail goes only to the newly notified recipients.
  const result = await runReminderSweep({ db, fetchFn: fetch, apiKey: RESEND_API_KEY });
  if (!result.ok) {
    console.error('send-checkin-reminder: sweep failed:', result.detail);
    return new Response(JSON.stringify({ error: result.error }), {
      headers: { 'Content-Type': 'application/json' },
      status: result.status,
    });
  }

  return new Response(JSON.stringify({
    reminded: result.reminded,
    week_start: result.week_start,
    emailed: result.emails.sent,
    email_failed: result.emails.failed,
  }), {
    headers: { 'Content-Type': 'application/json' },
    status: 200,
  });
});
