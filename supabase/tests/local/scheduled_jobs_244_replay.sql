-- Migration 244 regression (architecture review R3-14: scheduled jobs bounded, fail-closed, once).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   S01-S07  enqueue_weekly_checkin_reminders: one reminder per CLIENT per week (not per
--            relationship), none for a client who checked in, nothing on a retry, no 1000-row cap,
--            Monday-only, service-only, and the dedup ledger is unreachable to members
--   S08      notify_once: once per key
--   S09      ai_insights: one row per (user, type, day)
--   S10-S14  ai_cron_targets / ai_cron_generate: server-evidenced activity only (no daily_scores),
--            already-served users skipped, bounded per run, and the HTTP fan-out obeys all three
-- On 000-243 the S-rows FAIL (the objects do not exist / ai_cron_generate still fans out to
-- daily_scores users); on 000-244 every row PASSes. Output: `PASS|id|detail` / `FAIL|id|detail`.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;
create temp table cap(body jsonb);            -- captured net.http_post bodies (S13/S14)

create function pg_temp.run_as(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

-- Service path: evaluate a scalar expression; '<value>' or 'ERR <sqlstate>:<msg>'.
create function pg_temp.val(expr text) returns text language plpgsql as $$
declare v text;
begin
  begin execute 'select (' || expr || ')::text' into v;
  exception when others then v := 'ERR ' || sqlstate || ':' || left(sqlerrm, 60); end;
  return coalesce(v, 'null');
end $$;

-- Fixtures -------------------------------------------------------------------------------------
--   K1, K2 coaches; A client of BOTH; B client of K1 who checked in this week; D client of K1 who
--   cancelled; M a member with daily_scores only; W a member with a recent workout session.
insert into auth.users(id,email) values
  ('52230000-0000-0000-0000-0000000000c1','sj-k1@local'),('52230000-0000-0000-0000-0000000000c2','sj-k2@local'),
  ('52230000-0000-0000-0000-0000000000a1','sj-a@local'), ('52230000-0000-0000-0000-0000000000b1','sj-b@local'),
  ('52230000-0000-0000-0000-0000000000d1','sj-d@local'), ('52230000-0000-0000-0000-0000000000e1','sj-m@local'),
  ('52230000-0000-0000-0000-0000000000f1','sj-w@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id in ('52230000-0000-0000-0000-0000000000c1','52230000-0000-0000-0000-0000000000c2');
set local session_replication_role = replica;     -- fixture volume only; behaviour runs with triggers on
insert into public.coach_client_relationships(coach_id,client_id,status) values
  ('52230000-0000-0000-0000-0000000000c1','52230000-0000-0000-0000-0000000000a1','active'),
  ('52230000-0000-0000-0000-0000000000c2','52230000-0000-0000-0000-0000000000a1','active'),
  ('52230000-0000-0000-0000-0000000000c1','52230000-0000-0000-0000-0000000000b1','active'),
  ('52230000-0000-0000-0000-0000000000c1','52230000-0000-0000-0000-0000000000d1','cancelled');
insert into public.weekly_checkins(user_id, week_number, week_start_date, created_at) values ('52230000-0000-0000-0000-0000000000b1', 1, date_trunc('week', now())::date, now());
-- 1,200 more active clients of K1 (beyond PostgREST's 1,000-row page)
insert into auth.users(id,email)
  select ('52231000-0000-0000-0000-'||lpad(g::text,12,'0'))::uuid, 'sjv'||g||'@local' from generate_series(1,1200) g;
insert into public.user_profiles(id,email,role,first_name,last_name) select id, email, 'client', 'V', 'L' from auth.users where email like 'sjv%@local';
insert into public.coach_client_relationships(coach_id,client_id,status)
  select '52230000-0000-0000-0000-0000000000c1', id, 'active' from auth.users where email like 'sjv%@local';
-- AI cron fixtures
insert into public.daily_scores(user_id, score_date) values ('52230000-0000-0000-0000-0000000000e1', current_date);
insert into public.workout_sessions(user_id, workout_title, status, started_at)
  values ('52230000-0000-0000-0000-0000000000f1', 'W', 'completed', now() - interval '1 day');
-- the 1,200 extra clients each trained 3 days ago: 1,201 eligible users, more than one run's bound
insert into public.workout_sessions(user_id, workout_title, status, started_at)
  select id, 'V', 'completed', now() - interval '3 days' from auth.users where email like 'sjv%@local';
set local session_replication_role = origin;

-- Capture the HTTP fan-out instead of sending it (rolled back with everything else).
create or replace function net.http_post(url text, body jsonb default '{}'::jsonb, params jsonb default '{}'::jsonb,
                                         headers jsonb default '{}'::jsonb, timeout_milliseconds integer default 5000)
returns bigint language sql as $f$ insert into pg_temp.cap(body) values (body) returning 1::bigint $f$;
insert into vault.secrets(name, secret) values ('service_role_key', 'fake-local-key'), ('project_url', 'http://127.0.0.1:1');

do $$
declare
  A constant uuid := '52230000-0000-0000-0000-0000000000a1';
  B constant uuid := '52230000-0000-0000-0000-0000000000b1';
  D constant uuid := '52230000-0000-0000-0000-0000000000d1';
  M constant uuid := '52230000-0000-0000-0000-0000000000e1';
  W constant uuid := '52230000-0000-0000-0000-0000000000f1';
  mon date := date_trunc('week', now())::date;      -- this week's Monday
  v text; n int; n2 int; j jsonb;
begin
  -- ── weekly check-in reminders ────────────────────────────────────────────────────────────
  v := pg_temp.val(format('public.enqueue_weekly_checkin_reminders(%L)', mon));
  if v like 'ERR%' then j := null; else j := v::jsonb; end if;
  select count(*) into n from public.notifications where recipient_id = A and type = 'checkin_reminder';
  insert into res values ('S01 a client with TWO coaches gets ONE reminder (per client, not per relationship)',
    j is not null and n = 1, 'n='||n||' '||left(v, 60));
  select count(*) into n from public.notifications where recipient_id in (B, D) and type = 'checkin_reminder';
  insert into res values ('S02 a client who checked in this week, and an ended relationship, get none', j is not null and n = 0, 'n='||n);
  select count(*) into n from public.notifications n0 join auth.users u on u.id = n0.recipient_id
   where u.email like 'sjv%@local' and n0.type = 'checkin_reminder';
  insert into res values ('S03 all 1,200 extra clients are reminded in one run (no 1,000-row cap)',
    n = 1200 and (j->>'notified')::int >= 1201, 'n='||n||' notified='||coalesce(j->>'notified','-'));
  insert into res values ('S04 the result names the recipients for the e-mail step (id + email)',
    j is not null and jsonb_array_length(j->'recipients') = (j->>'notified')::int
      and exists (select 1 from jsonb_array_elements(j->'recipients') e where (e->>'id')::uuid = A and e ? 'email'),
    coalesce(left((j->'recipients'->0)::text, 80), '-'));
  select count(*) into n from public.notifications where type = 'checkin_reminder';
  v := pg_temp.val(format('public.enqueue_weekly_checkin_reminders(%L)', mon));
  select count(*) into n2 from public.notifications where type = 'checkin_reminder';
  insert into res values ('S05 a retry in the same week reminds nobody again (idempotent)',
    v not like 'ERR%' and (v::jsonb->>'notified')::int = 0 and n2 = n, 'added='||(n2-n)||' '||left(v,50));
  v := pg_temp.val(format('public.enqueue_weekly_checkin_reminders(%L)', mon + 2));
  insert into res values ('S06 a week start that is not a Monday is refused (22023)', v like 'ERR 22023%', v);

  -- service-only objects
  insert into res values ('S07a a member cannot run the reminder sweep',
    pg_temp.run_as(M, format('select public.enqueue_weekly_checkin_reminders(%L)', mon)) like '42501%',
    pg_temp.run_as(M, format('select public.enqueue_weekly_checkin_reminders(%L)', mon)));
  insert into res values ('S07b a member cannot read the dedup ledger',
    pg_temp.run_as(M, 'select * from public.notification_dedup_keys') like '42501%',
    pg_temp.run_as(M, 'select * from public.notification_dedup_keys'));
  insert into res values ('S07c a member cannot pre-claim another member''s reminder key',
    pg_temp.run_as(M, format($q$insert into public.notification_dedup_keys(dedup_key,recipient_id) values ('checkin_reminder:%s:%s', %L)$q$, A, mon + 7, A)) like '42501%',
    pg_temp.run_as(M, format($q$insert into public.notification_dedup_keys(dedup_key,recipient_id) values ('checkin_reminder:%s:%s', %L)$q$, A, mon + 7, A)));
  insert into res values ('S07d a member cannot call notify_once or ai_cron_targets',
    pg_temp.run_as(M, format($q$select public.notify_once('x', %L, 'phish', 't', 'b')$q$, A)) like '42501%'
      and pg_temp.run_as(M, $q$select public.ai_cron_targets('daily_insight', 10)$q$) like '42501%',
    pg_temp.run_as(M, $q$select public.ai_cron_targets('daily_insight', 10)$q$));

  -- ── notify_once ─────────────────────────────────────────────────────────────────────────
  v := pg_temp.val(format($q$public.notify_once('ai_accountability:%s:%s', %L, 'ai_accountability', 'T', 'B')$q$, W, current_date, W))
       || '/' || pg_temp.val(format($q$public.notify_once('ai_accountability:%s:%s', %L, 'ai_accountability', 'T', 'B')$q$, W, current_date, W));
  select count(*) into n from public.notifications where recipient_id = W and type = 'ai_accountability';
  insert into res values ('S08 notify_once sends once per key (true, then false; one notice)', v = 'true/false' and n = 1, v||' n='||n);

  -- ── ai_insights: one per (user, type, day) ────────────────────────────────────────────────
  insert into public.ai_insights(user_id, type, for_date, title) values (W, 'daily_insight', current_date, 'first');
  begin
    insert into public.ai_insights(user_id, type, for_date, title) values (W, 'daily_insight', current_date, 'second');
    v := 'inserted';
  exception when others then v := 'ERR ' || sqlstate || ':' || left(sqlerrm, 60); end;
  insert into res values ('S09 a second daily insight for the same day is refused (unique key; the engine upserts)',
    v like 'ERR 23505%', v);

  -- ── the scheduled AI fan-out ───────────────────────────────────────────────────────────
  v := pg_temp.val($q$(select string_agg(t::text, ',') from public.ai_cron_targets('weekly_review', 5000) t where t in ('52230000-0000-0000-0000-0000000000e1','52230000-0000-0000-0000-0000000000f1'))$q$);
  insert into res values ('S10 targets are server-evidenced (workout session) and exclude a daily_scores-only member',
    v = W::text, v);
  v := pg_temp.val($q$(select count(*) from public.ai_cron_targets('daily_insight', 5000) t where t = '52230000-0000-0000-0000-0000000000f1')$q$);
  insert into res values ('S11 a member already served today is skipped (daily_insight)', v = '0', v);
  v := pg_temp.val($q$(select count(*) from public.ai_cron_targets('weekly_review', 1))$q$);
  insert into res values ('S12 the target set is bounded by p_max', v = '1', v);

  delete from pg_temp.cap;
  v := pg_temp.val($q$public.ai_cron_generate('weekly_review')$q$);
  select count(*) into n from pg_temp.cap where body->>'user_id' = M::text;
  select count(*) into n2 from pg_temp.cap where body->>'user_id' = W::text;
  insert into res values ('S13 ai_cron_generate no longer calls the engine for a daily_scores-only member',
    v not like 'ERR%' and n = 0 and n2 = 1, 'm='||n||' w='||n2||' '||v);
  select count(*) into n from pg_temp.cap;
  insert into res values ('S14 ai_cron_generate is bounded per run (500 calls for 1,201 eligible users)', n = 500, 'calls='||n);
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
