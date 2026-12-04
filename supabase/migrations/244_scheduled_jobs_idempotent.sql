-- Migration 244. The scheduled jobs are bounded, fail closed, and do each thing once.
-- (Phase 5 architecture review R3, finding R3-14.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["244"]. Adds one server-only table, three functions, one unique index,
-- and replaces the body of ai_cron_generate(text). No policy or data change. Depends on 076/123
-- (ai_cron_generate, project_base_url, the cron schedules -- untouched), 209 (notification insert
-- rules; the definer functions below write on the system path exactly as the old Edge code did).
-- Paired with the Edge Function changes in the same commit series:
--   supabase/functions/send-checkin-reminder/{index.ts, reminders.mjs}
--   supabase/functions/ai-coaching-engine/{index.ts, persist.mjs}
--
-- SEC-R3 BOUNDARY (checked): none of these is Copilot, predict_client, evaluate_week,
-- regenerate_program, the reportFailure() sink or the AI workout build (ai-generate-workout /
-- build_workout). ai-coaching-engine is the member's AI coach (daily brief, reviews, nudges) and
-- calls only ai_detect_patterns / ai_adjust_nutrition; it is not touched beyond persistence.
--
-- THE DEFECTS (supabase/tests/local/scheduled_jobs_244_replay.sql and
-- supabase/tests/functions/scheduled_jobs.test.mjs; both FAIL before)
--   send-checkin-reminder: reads active relationships with no paging (PostgREST caps it at 1000),
--     ignores every read error -- a failed weekly_checkins read becomes "nobody checked in" and
--     reminds EVERY client -- sends one reminder per RELATIONSHIP (a client with two coaches gets
--     two), and has no dedup, so a retry or a second cron run reminds everyone again.
--   ai-coaching-engine: delete-then-insert of today's insight with no unique key (two concurrent
--     runs leave two), and an accountability notification on EVERY call.
--   ai_cron_generate: unbounded fan-out (one HTTP call per active user per run, no cap), and the
--     target set includes anyone with a daily_scores row -- a table the client writes itself.
--
-- THE FIX (decision-free mechanism; the two values marked DRAFT are the owner's to set)
--   1. notification_dedup_keys: one row per (purpose, recipient, period) a scheduled notice was
--      sent for. Server-only (RLS on, no policy, no grant to anon/authenticated), so no member can
--      pre-claim another member's key to suppress their reminder.
--   2. enqueue_weekly_checkin_reminders(p_week_start date) -> jsonb: ONE statement derives the
--      targets (DISTINCT clients with an active relationship and no check-in since p_week_start --
--      no row cap), claims a key per client per week (ON CONFLICT DO NOTHING) and inserts the in-app
--      notice only for keys it newly claimed, returning just those recipients for the e-mail step.
--      A retry, or a second run in the same week, claims nothing and returns nothing. Any read
--      error raises, so the Edge Function fails closed (reminds nobody, answers 500).
--   3. notify_once(key, recipient, type, title, body, data) -> boolean: the same claim-then-insert
--      for one notice; ai-coaching-engine's accountability nudge uses it (one per user per day).
--   4. ai_insights_one_per_day: UNIQUE (user_id, type, for_date), so the engine upserts and a
--      concurrent or repeated run replaces today's insight instead of adding a second.
--      DISCLOSED (integration review IR-10): one writer does NOT upsert -- ai_adjust_nutrition (124:123)
--      does a plain INSERT of type 'nutrition_adjustment' with the default for_date. A SECOND nutrition
--      adjustment on the same day now raises 23505 and that call's plan update rolls back (the
--      ai-coaching-engine swallows the error). In effect at most one automatic calorie adjustment per
--      member per day. Not changed here; making it explicit (day guard or ON CONFLICT DO NOTHING) is a
--      follow-up.
--   5. ai_cron_generate(text): the target set is server-evidenced activity only (workout_sessions,
--      whose started_at 207 stamps server-side), daily_scores is dropped; users already served
--      today (daily_insight) / in the last 6 days (weekly_review) are skipped; at most
--      v_max_per_run (DRAFT 500) calls per run, most recently active first. Exposed as
--      ai_cron_targets(p_type, p_max) so the set is testable without HTTP.
--
-- ── BEFORE APPLYING (owner / admin, READ-ONLY) ─────────────────────────────────────────────
--   select user_id, type, for_date, count(*) from public.ai_insights
--    group by 1, 2, 3 having count(*) > 1 limit 20;
--   If this returns rows, the unique index cannot be built and this migration STOPS with a clear
--   error (it does not delete anything). Removing the older duplicates is a data decision
--   (NEW-AI-INSIGHT-DEDUPE): e.g. keep the newest per (user_id, type, for_date).
--
-- DRAFT VALUES (owner, NEW-AI-CRON-BATCH): v_max_per_run = 500 calls per cron run; the weekly
--   review skip window = 6 days. Changing either is a one-line CREATE OR REPLACE.
-- BEHAVIOUR CHANGE TO NOTE: a member whose only recent activity is daily_scores (client-written)
--   no longer receives the scheduled AI brief; whether entitlement (ai_guided plan) should ALSO
--   gate the scheduled brief is NEW-AI-CRON-ENTITLEMENT (not changed here).
--
-- Rollback: DROP FUNCTION enqueue_weekly_checkin_reminders(date), notify_once(...),
--   ai_cron_targets(text, int); DROP INDEX ai_insights_one_per_day; DROP TABLE
--   notification_dedup_keys; re-run 123's CREATE OR REPLACE FUNCTION ai_cron_generate(text).

BEGIN;

DO $dep_c3$
BEGIN
  -- Phase 6 WP3-C3 dependency guard: 244's "server-evidenced" targets rely on 207's server-owned session lifecycle.
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.workout_sessions') AND tgname = 'trg_workout_sessions_server_lifecycle' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'migration 244 requires migrations 207 to be applied first';
  END IF;
END
$dep_c3$;

-- ── 1 · the dedup ledger ─────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.notification_dedup_keys (
  dedup_key    text PRIMARY KEY,
  recipient_id uuid NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.notification_dedup_keys ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.notification_dedup_keys FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.notification_dedup_keys TO service_role;
COMMENT ON TABLE public.notification_dedup_keys IS
  '244 (R3-14) · one row per scheduled notice already sent: <purpose>:<recipient>:<period>. '
  'Server-only: RLS on with no policy, no anon/authenticated grant, so no member can claim a key '
  'for someone else. Retention is not decided (R3-12 family).';

-- ── 2 · weekly check-in reminders: targets + dedup + notice in one statement ──────────────
CREATE OR REPLACE FUNCTION public.enqueue_weekly_checkin_reminders(p_week_start date)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE v_out jsonb;
BEGIN
  IF p_week_start IS NULL OR extract(isodow FROM p_week_start) <> 1 THEN
    RAISE EXCEPTION 'enqueue_weekly_checkin_reminders: p_week_start must be a Monday (got %)', p_week_start
      USING ERRCODE = '22023';
  END IF;

  WITH targets AS (
    SELECT DISTINCT r.client_id AS uid
      FROM public.coach_client_relationships r
     WHERE r.status = 'active' AND r.client_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.weekly_checkins w
                        WHERE w.user_id = r.client_id
                          AND w.created_at >= p_week_start::timestamptz)
  ), claimed AS (
    INSERT INTO public.notification_dedup_keys (dedup_key, recipient_id)
    SELECT 'checkin_reminder:' || t.uid || ':' || p_week_start, t.uid FROM targets t
    ON CONFLICT (dedup_key) DO NOTHING
    RETURNING recipient_id
  ), sent AS (
    INSERT INTO public.notifications (recipient_id, type, title, body, data, read)
    SELECT c.recipient_id, 'checkin_reminder', 'Weekly Check-In Reminder',
           'It''s Sunday! Time to complete your weekly check-in and keep your streak alive.',
           jsonb_build_object('action', 'open_checkin'), false
      FROM claimed c
    RETURNING recipient_id
  )
  SELECT jsonb_build_object(
           'week_start', p_week_start,
           'notified', count(*),
           'recipients', coalesce(jsonb_agg(jsonb_build_object(
                            'id', s.recipient_id, 'first_name', p.first_name, 'email', p.email)
                          ORDER BY s.recipient_id), '[]'::jsonb))
    INTO v_out
    FROM sent s LEFT JOIN public.user_profiles p ON p.id = s.recipient_id;
  RETURN v_out;
END;
$$;
ALTER FUNCTION public.enqueue_weekly_checkin_reminders(date) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.enqueue_weekly_checkin_reminders(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.enqueue_weekly_checkin_reminders(date) TO service_role;

-- ── 3 · one notice per dedup key ─────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.notify_once(
  p_dedup_key text, p_recipient uuid, p_type text, p_title text, p_body text,
  p_data jsonb DEFAULT '{}'::jsonb
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE v_claimed int;
BEGIN
  IF p_dedup_key IS NULL OR btrim(p_dedup_key) = '' OR p_recipient IS NULL THEN
    RAISE EXCEPTION 'notify_once: a dedup key and a recipient are required' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.notification_dedup_keys (dedup_key, recipient_id)
  VALUES (p_dedup_key, p_recipient)
  ON CONFLICT (dedup_key) DO NOTHING;
  GET DIAGNOSTICS v_claimed = ROW_COUNT;
  IF v_claimed = 0 THEN
    RETURN false;                       -- already sent for this key
  END IF;
  INSERT INTO public.notifications (recipient_id, type, title, body, data, read)
  VALUES (p_recipient, p_type, p_title, p_body, coalesce(p_data, '{}'::jsonb), false);
  RETURN true;
END;
$$;
ALTER FUNCTION public.notify_once(text, uuid, text, text, text, jsonb) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.notify_once(text, uuid, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.notify_once(text, uuid, text, text, text, jsonb) TO service_role;

-- ── 4 · one insight per (user, type, day) ────────────────────────────────────────────────
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.ai_insights
              GROUP BY user_id, type, for_date HAVING count(*) > 1) THEN
    RAISE EXCEPTION '244: ai_insights holds duplicate (user_id, type, for_date) rows; the unique key '
      'cannot be built. Run the header''s read-only query; removing the older duplicates is an owner '
      'data decision (NEW-AI-INSIGHT-DEDUPE). Nothing was changed.' USING ERRCODE = '23505';
  END IF;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS ai_insights_one_per_day
  ON public.ai_insights (user_id, type, for_date);

-- ── 5 · the scheduled AI fan-out: server-evidenced, bounded, not repeated ─────────────────
CREATE OR REPLACE FUNCTION public.ai_cron_targets(p_type text, p_max int)
RETURNS SETOF uuid
LANGUAGE sql STABLE SET search_path TO 'public', 'pg_temp'
AS $$
  SELECT a.user_id
    FROM (SELECT ws.user_id, max(ws.started_at) AS last_at
            FROM public.workout_sessions ws
           WHERE ws.started_at > now() - interval '14 days' AND ws.user_id IS NOT NULL
           GROUP BY ws.user_id) a
   WHERE NOT (p_type = 'daily_insight' AND EXISTS (
                SELECT 1 FROM public.ai_insights i
                 WHERE i.user_id = a.user_id AND i.type = 'daily_insight' AND i.for_date = current_date))
     AND NOT (p_type = 'weekly_review' AND EXISTS (
                SELECT 1 FROM public.ai_reviews r
                 WHERE r.user_id = a.user_id AND r.created_at > now() - interval '6 days'))   -- DRAFT window
   ORDER BY a.last_at DESC, a.user_id
   LIMIT greatest(coalesce(p_max, 0), 0);
$$;
ALTER FUNCTION public.ai_cron_targets(text, int) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.ai_cron_targets(text, int) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ai_cron_targets(text, int) TO service_role;

-- Body as 123 left it (SECURITY DEFINER, the pinned search_path, the Vault lookups and their
-- fail-closed early returns are reproduced exactly; CREATE OR REPLACE keeps the grants), with the
-- loop now over ai_cron_targets(p_type, v_max_per_run).
CREATE OR REPLACE FUNCTION public.ai_cron_generate(p_type text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions, vault AS $$
declare
  v_key  text;
  v_base text;
  v_url  text;
  v_max_per_run constant int := 500;   -- DRAFT (owner, NEW-AI-CRON-BATCH)
  u record;
begin
  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'service_role_key';
  if v_key is null then
    raise notice 'ai_cron_generate: vault secret "service_role_key" not set — skipping';
    return;
  end if;

  v_base := public.project_base_url();
  if v_base is null then
    raise notice 'ai_cron_generate: vault secret "project_url" not set — skipping';
    return;
  end if;
  v_url := v_base || '/functions/v1/ai-coaching-engine';

  -- 244 (R3-14): server-evidenced activity only (workout_sessions.started_at is stamped by the
  -- server, 207), never the client-written daily_scores; users already served are skipped; at
  -- most v_max_per_run calls per run.
  for u in select t as id from public.ai_cron_targets(p_type, v_max_per_run) t
  loop
    perform net.http_post(
      url     := v_url,
      headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || v_key),
      body    := jsonb_build_object('type', p_type, 'user_id', u.id));
  end loop;
end;
$$;

COMMIT;
