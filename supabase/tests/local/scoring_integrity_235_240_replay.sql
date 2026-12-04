-- Migrations 235-240 regression: decision-free scoring integrity (Phase 5 scoring workstream).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   235  score tables are written only by the server (no client INSERT/UPDATE/DELETE/TRUNCATE grant)
--   236  minimum-app-build mechanism, OFF by default (OD-24)
--   237  award_points / penalize_points: points and category come from the server's rule table, the
--        dedup key must be the action's own key, and an award that names a row must name the
--        caller's own row in the state the action needs (REVIEW_3 D5, S-04, S-06; P4 G/X rows)
--   238  daily_scores: a day's components stay inside the app's own maxima, the total is their sum,
--        and a member writes only (about) today's row
--   239  challenge participation: a join starts at zero progress, progress is a finite non-negative
--        number, and a participation is not moved to another challenge
--   240  workout_logs: one log per workout session, bound by the server, written by the server when
--        the session completes, never rewritten (review R3-8)
--   R3-1 delete-then-redo: deleting evidence and redoing it re-opens no award (rows DR1-DR4)
--
-- Every client call is issued as `authenticated` with JWT claims (RLS on), in the shipped app's
-- own shape where it has one (score_engine.dart, cited per row), including the LEGACY shapes of
-- builds before E4 (meal_log with a timestamp reference, book_session with the slot id).
-- On 000-219 the refusal rows FAIL: that is the reproduction. On 000-240 every row PASSes.
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated, anon;

-- Run `stmt` as `u` (role authenticated, RLS on) with optional request headers; returns
-- 'ok:<scalar>' (the statement's single value) or '<SQLSTATE>:<message>'.
create function pg_temp.run_as(u uuid, stmt text, hdr text default null) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  perform set_config('request.headers', coalesce(hdr, '{}'), true);
  set local role authenticated;
  begin execute stmt into r; r := 'ok:'||coalesce(r,'null');
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.headers', '', true);
  return r;
end $$;
-- The same for a statement that returns nothing (TRUNCATE): 'ok' or '<SQLSTATE>:<message>'.
create function pg_temp.run_as_x(u uuid, stmt text) returns text language plpgsql as $$
declare r text := 'ok';
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.run_anon(stmt text) returns text language plpgsql as $$
declare r text;
begin
  set local role anon;
  begin execute stmt into r; r := 'ok:'||coalesce(r,'null');
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  return r;
end $$;
-- award_points exactly as ScoreEngine._award sends it.
create function pg_temp.aw(u uuid, cat text, act text, pts int, rt text, rid text, k text, hdr text default null)
returns text language sql as $$
  select pg_temp.run_as(u, format('select public.award_points(%L,%L,%s,%L,%L,%L)::text', cat, act, pts, rt, rid, k), hdr)
$$;
create function pg_temp.life(u uuid) returns int language sql as $$
  select coalesce((select lifetime_score from public.user_scores where user_id = u), 0)
$$;
create function pg_temp.nev(u uuid, act text) returns int language sql as $$
  select count(*)::int from public.score_events where user_id = u and action = act
$$;
-- Days as the app writes them: DateTime.now() on the device, which is within one day of UTC.
create function pg_temp.d(off int) returns text language sql as $$
  select to_char((now() at time zone 'UTC')::date + off, 'YYYY-MM-DD')
$$;
-- ScoreEngine._week: the device's Monday, '${y}-${m}-${d}' (not zero-padded).
create function pg_temp.wk(off int) returns text language sql as $$
  select to_char(date_trunc('week', (now() at time zone 'UTC')::date + off), 'YYYY-FMMM-FMDD')
$$;

do $g$ begin execute 'grant execute on function gen_random_bytes(integer) to authenticated'; exception when others then null; end $g$;

-- Fixtures (as postgres: the service path) -----------------------------------------------------
--   M  member, K's client     M2 another member     K coach     V vendor hosting EV
insert into auth.users(id,email) values
  ('a2200000-0000-0000-0000-0000000000a1','si-member@local'),
  ('a2200000-0000-0000-0000-0000000000a2','si-member2@local'),
  ('a2200000-0000-0000-0000-0000000000c1','si-coach@local'),
  ('a2200000-0000-0000-0000-0000000000e1','si-vendor@local'),
  ('a2200000-0000-0000-0000-0000000000a3','si-worker@local'),
  ('a2200000-0000-0000-0000-0000000000a4','si-nosession@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach'  where id='a2200000-0000-0000-0000-0000000000c1';
update public.user_profiles set role='vendor' where id='a2200000-0000-0000-0000-0000000000e1';
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ('a2200000-0000-0000-0000-0000000000c1','a2200000-0000-0000-0000-0000000000a1','active','coach');
insert into public.events(id,title,event_date,vendor_id,status) values
  ('a2200000-0000-0000-0000-00000000ee01','Run club',now()-interval '1 hour','a2200000-0000-0000-0000-0000000000e1','published'),
  ('a2200000-0000-0000-0000-00000000ee02','Yoga',now()+interval '3 days','a2200000-0000-0000-0000-0000000000e1','published');
insert into public.coach_availability(id,coach_id,slot_time,is_booked) values
  ('a2200000-0000-0000-0000-0000000005a1','a2200000-0000-0000-0000-0000000000c1', now()+interval '2 days', false),
  ('a2200000-0000-0000-0000-0000000005a2','a2200000-0000-0000-0000-0000000000c1', now()+interval '3 days', false),
  ('a2200000-0000-0000-0000-0000000005a3','a2200000-0000-0000-0000-0000000000c1', now()+interval '4 days', false),
  ('a2200000-0000-0000-0000-0000000005a4','a2200000-0000-0000-0000-0000000000c1', now()+interval '5 days', false);
insert into public.challenges(id,coach_id,title,type,target_value,status) values
  ('a2200000-0000-0000-0000-00000000cc01','a2200000-0000-0000-0000-0000000000c1','10 workouts','workout',10,'active'),
  ('a2200000-0000-0000-0000-00000000cc02','a2200000-0000-0000-0000-0000000000c1','Steps','steps',10000,'active');

-- ============================================================================================
-- 237 · award_points: the server's points, the action's own key, the caller's own evidence
-- ============================================================================================
do $$
declare
  M  constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  M2 constant uuid := 'a2200000-0000-0000-0000-0000000000a2';
  K  constant uuid := 'a2200000-0000-0000-0000-0000000000c1';
  V  constant uuid := 'a2200000-0000-0000-0000-0000000000e1';
  r text; r2 text; r3 text; l0 int; l1 int; n int; x text;
  s_done uuid := 'a2200000-0000-0000-0000-00000000d001';
  s_open uuid := 'a2200000-0000-0000-0000-00000000d002';
  s_m2   uuid := 'a2200000-0000-0000-0000-00000000d003';
  meal1  uuid := 'a2200000-0000-0000-0000-00000000f001';
  meal2  uuid := 'a2200000-0000-0000-0000-00000000f002';
  mealm2 uuid := 'a2200000-0000-0000-0000-00000000f003';
  hab    uuid := 'a2200000-0000-0000-0000-00000000b001';
  habm2  uuid := 'a2200000-0000-0000-0000-00000000b002';
  ai_open uuid := 'a2200000-0000-0000-0000-00000000a101';
  ai_done uuid := 'a2200000-0000-0000-0000-00000000a102';
  ai_m2   uuid := 'a2200000-0000-0000-0000-00000000a103';
  call_new  uuid := 'a2200000-0000-0000-0000-0000000ca001';
  call_leg  uuid := 'a2200000-0000-0000-0000-0000000ca002';
  call_canc uuid := 'a2200000-0000-0000-0000-0000000ca003';
  call_done uuid := 'a2200000-0000-0000-0000-0000000ca004';
  call_free uuid := 'a2200000-0000-0000-0000-0000000ca005';
  EV  constant uuid := 'a2200000-0000-0000-0000-00000000ee01';
  EV2 constant uuid := 'a2200000-0000-0000-0000-00000000ee02';
  CH  constant uuid := 'a2200000-0000-0000-0000-00000000cc01';
  CH2 constant uuid := 'a2200000-0000-0000-0000-00000000cc02';
begin
  -- Evidence rows, written on the service path ------------------------------------------------
  insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,started_at) values
    (s_done, M,  'wk-done', 'Legs', 'completed',   now()-interval '40 minutes'),
    (s_open, M,  'wk-open', 'Arms', 'in_progress', now()-interval '5 minutes'),
    (s_m2,   M2, 'wk-m2',   'Back', 'completed',   now()-interval '1 hour');
  insert into public.nutrition_logs(id,user_id,food_name,calories) values
    (meal1, M, 'Oats', 300), (mealm2, M2, 'Rice', 400);
  insert into public.client_habits(id,client_id,coach_id,name) values
    (hab, M, K, 'Drink water'), (habm2, M2, null, 'Walk');
  insert into public.action_items(id,client_id,coach_id,title,status,created_by) values
    (ai_open, M, K, 'Stretch', 'pending', 'coach'),
    (ai_done, M, K, 'Walk 5k', 'completed', 'coach'),
    (ai_m2,  M2, null, 'Read', 'completed', 'client');
  insert into public.weekly_checkins(user_id,week_number,week_start_date,status) values
    (M, 1, date_trunc('week', (now() at time zone 'UTC')::date)::date, 'submitted'),
    (M, 1, date_trunc('week', (now() at time zone 'UTC')::date)::date - 35, 'submitted');
  insert into public.event_registrations(event_id,user_id,status) values (EV, M, 'confirmed'), (EV2, M, 'confirmed'), (EV, M2, 'confirmed');
  update public.event_registrations set checked_in_at=now(), status='attended' where event_id=EV and user_id in (M, M2);
  insert into public.challenge_participants(challenge_id,user_id,current_progress) values (CH, M, 0), (CH2, M2, 10000);
  insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,status) values
    (call_new,  M, K, 'a2200000-0000-0000-0000-0000000005a1', now()+interval '2 days', 'scheduled'),
    (call_leg,  M, K, 'a2200000-0000-0000-0000-0000000005a2', now()+interval '3 days', 'scheduled'),
    (call_canc, M, K, 'a2200000-0000-0000-0000-0000000005a3', now()+interval '4 days', 'scheduled'),
    (call_done, M, K, 'a2200000-0000-0000-0000-0000000005a4', now()-interval '1 day',  'scheduled'),
    (call_free, M, K, null,                                   now()+interval '6 days', 'scheduled');
  update public.coaching_calls set status='cancelled' where id=call_canc;
  update public.coaching_calls set status='completed' where id=call_done;

  -- A01 S1: the client chooses the points (P0, REVIEW_3 D1). The app's own call shape, 1,000,000 points.
  l0 := pg_temp.life(M);
  r := pg_temp.aw(M, 'workouts', 'workout_complete', 1000000, 'workout', 'wk-done', 'workout_complete:wk-done');
  l1 := pg_temp.life(M);
  insert into res values ('A01 the points are the server''s: workout_complete pays 25 whatever the client sends (S1/D1, P0)', l1 - l0 = 25, r||' gained='||(l1-l0));
  -- A02 the same award again: once per workout (positive control of dedup)
  r := pg_temp.aw(M, 'workouts', 'workout_complete', 25, 'workout', 'wk-done', 'workout_complete:wk-done');
  insert into res values ('A02 the same completed workout does not pay twice (positive control)', pg_temp.life(M) = l1 and r = 'ok:0', r);
  -- A03 an action that does not exist
  l0 := pg_temp.life(M);
  r := pg_temp.aw(M, 'bonus', 'free_points', 500, null, null, 'free:1');
  insert into res values ('A03 an unknown action pays nothing and is refused (S1)', pg_temp.life(M) = l0 and r like '22023%', r);
  -- A04 the category is the rule's, not the client's
  select category into x from public.score_events where user_id=M and action='workout_complete';
  insert into res values ('A04 the stored category is the rule''s', x = 'workouts', coalesce(x,'none'));
  -- A05 S2: a fresh caller-chosen key per call for a once-a-day action
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:x1');
  r2 := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:x2');
  r3 := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, null);
  insert into res values ('A05 a once-a-day award cannot be replayed with a fresh or missing key (S2)', pg_temp.life(M) = l0 and r like '22023%' and r2 like '22023%' and r3 like '22023%', r||' / '||r2||' / '||r3);
  -- A06 the day in a daily key is a day the device can be on (UTC-1 .. UTC+1), not any date
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:'||pg_temp.d(5));
  r2 := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:2020-01-01');
  r3 := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:'||pg_temp.d(-3));
  insert into res values ('A06 a daily key for another day (+5, 2020, -3) is refused', pg_temp.life(M) = l0 and r like '22023%' and r2 like '22023%' and r3 like '22023%', r||' / '||r2||' / '||r3);
  -- A07 positive: the app's key for the device's today, wherever the device is (UTC-1, UTC, UTC+1)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:'||pg_temp.d(0));
  r2 := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:'||pg_temp.d(0));
  r3 := pg_temp.aw(M, 'nutrition', 'protein_goal', 15, null, null, 'protein:'||pg_temp.d(-1));
  insert into res values ('A07 the app''s daily key pays once per device day (positive control)', pg_temp.life(M) - l0 = 30 and r='ok:15' and r2='ok:0' and r3='ok:15', r||' / '||r2||' / '||r3);
  -- A08 positive: every self-reported daily action the app sends, in its exact shape
  l0 := pg_temp.life(M);
  r := pg_temp.aw(M, 'nutrition', 'water_goal', 10, null, null, 'water:'||pg_temp.d(0))
    ||pg_temp.aw(M, 'nutrition', 'nutrition_day', 20, null, null, 'nutrition_day:'||pg_temp.d(0))
    ||pg_temp.aw(M, 'habits', 'habits_all', 20, null, null, 'habits_all:'||pg_temp.d(0))
    ||pg_temp.aw(M, 'checkins', 'photos_upload', 20, null, null, 'photos:'||pg_temp.d(0))
    ||pg_temp.aw(M, 'community', 'community_post', 5, null, null, 'post:'||pg_temp.d(0))
    ||pg_temp.aw(M, 'coaching', 'message_coach', 5, null, null, 'message_coach:'||pg_temp.d(0))
    ||pg_temp.aw(M, 'checkins', 'assessment', 25, null, null, 'assessment');
  insert into res values ('A08 every live self-reported award in the app''s exact shape still pays (positive control)', pg_temp.life(M) - l0 = 105, r||' gained='||(pg_temp.life(M)-l0));
  -- A09 the week bonus key is this device week's Monday, unpadded as the app writes it
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'workouts', 'workout_week_bonus', 50, null, null, 'workout_week:'||pg_temp.wk(0));
  r2 := pg_temp.aw(M, 'workouts', 'workout_week_bonus', 50, null, null, 'workout_week:'||pg_temp.wk(-21));
  r3 := pg_temp.aw(M, 'workouts', 'workout_week_bonus', 50, null, null, 'workout_week:'||to_char(date_trunc('week',(now() at time zone 'UTC')::date),'YYYY-MM-DD'));
  insert into res values ('A09 workout_week pays for this week''s key only (another week, a padded key: refused)', pg_temp.life(M) - l0 = 50 and r='ok:50' and r2 like '22023%' and (r3 like '22023%' or r3='ok:0'), r||' / '||r2||' / '||r3);
  -- A10 a once-ever key cannot be widened
  r := pg_temp.aw(M, 'checkins', 'assessment', 25, null, null, 'assessment:2');
  insert into res values ('A10 assessment has one key ever (assessment:2 refused)', r like '22023%', r);
  -- A11 no-reference actions do not store the caller's text (V02)
  r := pg_temp.aw(M, 'coaching', 'review_feedback', 5, 'evil', '<script>', 'review_feedback:'||pg_temp.d(0));
  select coalesce(ref_id,'NULL')||'/'||coalesce(ref_type,'NULL') into x from public.score_events where user_id=M and action='review_feedback';
  insert into res values ('A11 a self-reported award stores no caller-chosen ref_id/ref_type (V02)', x = 'NULL/NULL', r||' stored='||coalesce(x,'none'));

  -- W workouts ---------------------------------------------------------------------------------
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'workouts', 'workout_complete', 25, 'workout', 'wk-none', 'workout_complete:wk-none');
  r2 := pg_temp.aw(M, 'workouts', 'workout_complete', 25, 'workout', 'wk-open', 'workout_complete:wk-open');
  r3 := pg_temp.aw(M, 'workouts', 'workout_complete', 25, 'workout', 'wk-m2', 'workout_complete:wk-m2');
  insert into res values ('W01 workout_complete needs the caller''s own COMPLETED session (none / in progress / another member''s: refused)', pg_temp.life(M) = l0 and r like '42501%' and r2 like '42501%' and r3 like '42501%', r||' / '||r2||' / '||r3);
  r := pg_temp.aw(M, 'workouts', 'workout_complete', 25, 'workout', 'wk-done', 'workout_complete:wk-other');
  insert into res values ('W02 the key must be the referenced workout''s own key', r like '22023%', r);
  r := pg_temp.aw(M, 'workouts', 'workout_resume_finish', 15, 'workout', 'wk-open', 'workout_resume:wk-open');
  insert into res values ('W03 workout_resume_finish needs a completed session too', r like '42501%', r);
  -- workout_start: active_workout_screen.dart:421 awards right after the session is opened
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'workouts', 'workout_start', 5, 'workout', 'wk-none', 'workout_start:wk-none:'||pg_temp.d(0));
  r2 := pg_temp.aw(M, 'workouts', 'workout_start', 5, 'workout', 'wk-open', 'workout_start:wk-open:'||pg_temp.d(0));
  r3 := pg_temp.aw(M, 'workouts', 'workout_start', 5, 'workout', 'wk-open', 'workout_start:wk-open:'||pg_temp.d(1));
  insert into res values ('W04 workout_start pays once per opened session: none refused, open session +5, the same session on another day key refused', pg_temp.life(M) - l0 = 5 and r like '42501%' and r2 = 'ok:5' and r3 like '42501%', r||' / '||r2||' / '||r3);
  insert into public.workout_sessions(user_id,workout_id,workout_title,status,started_at) values (M,'wk-open','Arms','abandoned',now());
  update public.workout_sessions set started_at = now() + interval '1 second' where user_id=M and workout_id='wk-open' and status='abandoned';
  r := pg_temp.aw(M, 'workouts', 'workout_start', 5, 'workout', 'wk-open', 'workout_start:wk-open:'||pg_temp.d(1));
  insert into res values ('W05 a NEW session of the same workout pays its own start (positive control)', r = 'ok:5', r);

  -- N meals (nutrition_service.dart: candidate sends the nutrition_logs.id, builds before E4 a timestamp)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', mealm2::text, 'meal:'||mealm2);
  r2 := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', meal1::text, 'meal:'||meal1);
  r3 := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', meal1::text, 'meal:'||meal1);
  insert into res values ('N01 meal_log by row id: another member''s meal refused, own meal +5 once (positive control)', pg_temp.life(M) - l0 = 5 and r like '42501%' and r2='ok:5' and r3='ok:0', r||' / '||r2||' / '||r3);
  insert into public.nutrition_logs(id,user_id,food_name,calories) values (meal2, M, 'Eggs', 200);
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', '1764790000000001', 'meal:1764790000000001');
  r2 := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', '1764790000000002', 'meal:1764790000000002');
  r3 := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', '1764790000000003', 'meal:1764790000000003');
  insert into res values ('N02 legacy meal_log (timestamp reference): one award per own unpaid meal, never more (was unlimited)', pg_temp.life(M) - l0 = 5 and r = 'ok:5' and r2 like '42501%' and r3 like '42501%', r||' / '||r2||' / '||r3);
  r := pg_temp.aw(M, 'nutrition', 'meal_log', 5, 'meal', meal2::text, 'meal:'||meal2);
  insert into res values ('N03 a meal paid through the legacy shape does not pay again by its id', r = 'ok:0', r);

  -- H habits (habit_provider.dart:233, after logHabit upserts today's completed habit_logs row)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'habits', 'habit_complete', 5, 'habit', habm2::text, 'habit:'||habm2||':'||pg_temp.d(0));
  r2 := pg_temp.aw(M, 'habits', 'habit_complete', 5, 'habit', hab::text, 'habit:'||hab||':'||pg_temp.d(0));
  insert into res values ('HB1 habit_complete: another member''s habit, or own habit not logged done that day: refused', pg_temp.life(M) = l0 and r like '42501%' and r2 like '42501%', r||' / '||r2);
  insert into public.habit_logs(habit_id,user_id,logged_date,completed) values (hab, M, (now() at time zone 'UTC')::date, true);
  r := pg_temp.aw(M, 'habits', 'habit_complete', 5, 'habit', hab::text, 'habit:'||hab||':'||pg_temp.d(0));
  r2 := pg_temp.aw(M, 'habits', 'habit_complete', 5, 'habit', hab::text, 'habit:'||hab||':'||pg_temp.d(-1));
  insert into res values ('HB2 habit_complete pays for the day it was logged done, not for another day (positive control + refusal)', r = 'ok:5' and r2 like '42501%', r||' / '||r2);

  -- HB3 a member logs ANOTHER member's habit as done (habit_logs checks only user_id) and claims it
  insert into public.habit_logs(habit_id,user_id,logged_date,completed) values (habm2, M, (now() at time zone 'UTC')::date, true);
  r := pg_temp.aw(M, 'habits', 'habit_complete', 5, 'habit', habm2::text, 'habit:'||habm2||':'||pg_temp.d(0));
  insert into res values ('HB3 habit_complete for another member''s habit is refused even with a habit_logs row of one''s own', r like '42501%', r);

  -- C check-ins (weekly_checkin_service.dart:263: the device week's Monday, YYYY-MM-DD)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'checkins', 'checkin_weekly', 25, 'checkin', to_char(date_trunc('week',(now() at time zone 'UTC')::date) - interval '35 days','YYYY-MM-DD'), 'checkin:'||to_char(date_trunc('week',(now() at time zone 'UTC')::date) - interval '35 days','YYYY-MM-DD'));
  r2 := pg_temp.aw(M, 'checkins', 'checkin_weekly', 25, 'checkin', to_char(date_trunc('week',(now() at time zone 'UTC')::date) - interval '7 days','YYYY-MM-DD'), 'checkin:'||to_char(date_trunc('week',(now() at time zone 'UTC')::date) - interval '7 days','YYYY-MM-DD'));
  r3 := pg_temp.aw(M, 'checkins', 'checkin_weekly', 25, 'checkin', to_char(date_trunc('week',(now() at time zone 'UTC')::date),'YYYY-MM-DD'), 'checkin:'||to_char(date_trunc('week',(now() at time zone 'UTC')::date),'YYYY-MM-DD'));
  insert into res values ('C01 checkin_weekly pays for this week''s own check-in only (5 weeks back, no row last week: refused; this week +25)', pg_temp.life(M) - l0 = 25 and r like '42501%' and r2 like '42501%' and r3 = 'ok:25', r||' / '||r2||' / '||r3);

  -- E events (event_attend: no caller in the app; the host's check-in is the evidence since 205)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'community', 'event_attend', 50, 'event', EV2::text, 'event:'||EV2);
  r2 := pg_temp.aw(M, 'community', 'event_attend', 50, 'event', EV::text, 'event:'||EV);
  insert into res values ('E01 event_attend: registered but not checked in refused (S-04); checked in by the host +50', pg_temp.life(M) - l0 = 50 and r like '42501%' and r2 = 'ok:50', r||' / '||r2);
  update public.event_registrations set status='cancelled' where event_id=EV and user_id=M2;
  r := pg_temp.aw(M2, 'community', 'event_attend', 50, 'event', EV::text, 'event:'||EV);
  insert into res values ('E02 event_attend: a cancelled registration never pays', r like '42501%', r);

  -- G challenges (live_challenge_service.dart:87 join, :107 complete)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'challenges', 'challenge_join', 25, 'challenge', CH2::text, 'challenge_join:'||CH2);
  r2 := pg_temp.aw(M, 'challenges', 'challenge_join', 25, 'challenge', CH::text, 'challenge_join:'||CH);
  insert into res values ('G01 challenge_join needs own participation (not joined refused, joined +25)', pg_temp.life(M) - l0 = 25 and r like '42501%' and r2 = 'ok:25', r||' / '||r2);
  r := pg_temp.aw(M, 'challenges', 'challenge_complete', 100, 'challenge', CH::text, 'challenge_done:'||CH);
  insert into res values ('G02 challenge_complete needs the participation to reach the challenge''s target, not just exist (S-06, X03)', r like '42501%', r);
  r := pg_temp.aw(M2, 'challenges', 'challenge_complete', 100, 'challenge', CH2::text, 'challenge_done:'||CH2);
  insert into res values ('G03 challenge_complete pays at the target (positive control)', r = 'ok:100', r);
  -- G04 a participation row with NaN progress written before 239 (239's CHECK is NOT VALID, so such rows
  -- may exist): NaN sorts above every number, and must still not count as "at target"
  -- (the migration's own constraint text is put back verbatim, so a mutated constraint stays mutated)
  select pg_get_constraintdef(oid) into x from pg_constraint
   where conrelid = 'public.challenge_participants'::regclass and conname = 'challenge_participants_progress_finite_nonnegative';
  alter table public.challenge_participants drop constraint if exists challenge_participants_progress_finite_nonnegative;
  insert into public.challenge_participants(challenge_id,user_id,current_progress) values (CH2, M, 'NaN');
  if x is not null then
    execute 'alter table public.challenge_participants add constraint challenge_participants_progress_finite_nonnegative '
            || replace(x, ' NOT VALID', '') || ' NOT VALID';
  end if;
  r := pg_temp.aw(M, 'challenges', 'challenge_complete', 100, 'challenge', CH2::text, 'challenge_done:'||CH2);
  insert into res values ('G04 a legacy NaN progress row never counts as reaching the target', r like '42501%', r);

  -- I action items (action_item_service.dart:125, after the status='completed' update)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'coaching', 'action_item_complete', 10, 'action_item', ai_open::text, 'action_item:'||ai_open);
  r2 := pg_temp.aw(M, 'coaching', 'action_item_complete', 10, 'action_item', ai_m2::text, 'action_item:'||ai_m2);
  r3 := pg_temp.aw(M, 'coaching', 'action_item_complete', 10, 'action_item', ai_done::text, 'action_item:'||ai_done);
  insert into res values ('I01 action_item_complete: an open item or another member''s item refused; own completed item +10', pg_temp.life(M) - l0 = 10 and r like '42501%' and r2 like '42501%' and r3 = 'ok:10', r||' / '||r2||' / '||r3);

  -- B bookings (booking_screen.dart:511: candidate sends the call id + 'book:<slotId>'; before E4 the slot id)
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'coaching', 'book_session', 15, 'call', call_new::text, 'book:a2200000-0000-0000-0000-0000000005a1');
  r2 := pg_temp.aw(M, 'coaching', 'book_session', 15, 'call', 'a2200000-0000-0000-0000-0000000005a2', 'book:a2200000-0000-0000-0000-0000000005a2');
  insert into res values ('B01 book_session pays in both shipped shapes (call id + slot key; legacy slot id) (positive control)', pg_temp.life(M) - l0 = 30 and r = 'ok:15' and r2 = 'ok:15', r||' / '||r2);
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'coaching', 'book_session', 15, 'call', call_canc::text, 'book:a2200000-0000-0000-0000-0000000005a3');
  r2 := pg_temp.aw(M, 'coaching', 'book_session', 15, 'call', call_free::text, 'book:'||call_free);
  r3 := pg_temp.aw(M, 'coaching', 'book_session', 15, 'call', call_new::text, 'book:'||gen_random_uuid());
  insert into res values ('B02 book_session: a cancelled call, a slotless call, a key that is not the call''s slot: refused', pg_temp.life(M) = l0 and r like '42501%' and r2 like '42501%' and r3 like '22023%', r||' / '||r2||' / '||r3);
  r := pg_temp.aw(M2, 'coaching', 'book_session', 15, 'call', call_new::text, 'book:a2200000-0000-0000-0000-0000000005a1');
  insert into res values ('B03 book_session: another member''s call refused', r like '42501%', r);
  -- attend_session (no caller in the app): REVIEW_3 D5
  l0 := pg_temp.life(M);
  r  := pg_temp.aw(M, 'coaching', 'attend_session', 25, 'call', call_canc::text, 'attend:'||call_canc);
  r2 := pg_temp.aw(M, 'coaching', 'attend_session', 25, 'call', call_new::text, 'attend:'||call_new);
  r3 := pg_temp.aw(M, 'coaching', 'attend_session', 25, 'call', call_done::text, 'attend:'||call_done);
  insert into res values ('B04 attend_session: a cancelled call (D5) or one not yet held refused; a call the coach completed +25', pg_temp.life(M) - l0 = 25 and r like '42501%' and r2 like '42501%' and r3 = 'ok:25', r||' / '||r2||' / '||r3);

  -- P penalties (active_workout_screen.dart:1208/1223 -> penalize_points('workouts','idle_penalty',5))
  l0 := pg_temp.life(M);
  r := pg_temp.run_as(M, $q$select public.penalize_points('workouts','idle_penalty',5,null)::text$q$);
  insert into res values ('P01 the app''s idle penalty takes 5 (positive control)', l0 - pg_temp.life(M) = 5 and r = 'ok:5', r);
  l0 := pg_temp.life(M);
  r  := pg_temp.run_as(M, $q$select public.penalize_points('workouts','idle_penalty',100000,null)::text$q$);
  r2 := pg_temp.run_as(M, $q$select public.penalize_points('workouts','made_up',5,null)::text$q$);
  insert into res values ('P02 a penalty is the rule''s size, and only a penalty action exists', l0 - pg_temp.life(M) = 5 and r2 like '22023%', r||' / '||r2||' lost='||(l0 - pg_temp.life(M)));
  l0 := pg_temp.life(M2);
  r  := pg_temp.run_as(M2, format($q$select public.penalize_points('workouts','idle_penalty',5,%L)::text$q$, 'workout_complete:wk-m2'));
  r2 := pg_temp.aw(M2, 'workouts', 'workout_complete', 25, 'workout', 'wk-m2', 'workout_complete:wk-m2');
  insert into res values ('P03 a penalty cannot occupy an award''s dedup key', r2 = 'ok:25', r||' / '||r2);

  -- DR delete-then-redo (review R3-1): deleting evidence and doing it again re-opens no award
  l0 := pg_temp.life(M);
  x  := pg_temp.run_as(M, format('delete from public.workout_sessions where id=%L returning 1', s_done));
  insert into public.workout_sessions(user_id,workout_id,workout_title,status,started_at) values (M,'wk-done','Legs','completed',now());
  r  := pg_temp.aw(M, 'workouts', 'workout_complete', 25, 'workout', 'wk-done', 'workout_complete:wk-done');
  insert into res values ('DR1 delete a completed session and redo the workout: workout_complete does not pay again', r = 'ok:0' and pg_temp.life(M) = l0, 'delete='||x||' award='||r);
  x  := pg_temp.run_as(M, format('delete from public.coaching_calls where id=%L returning 1', call_new));
  if x <> 'ok:1' then
    -- Phase 5 integration: with 220 (member deletes keep evidence) a client's DELETE of its call
    -- matches no row (x = 'ok:null'). The call's COACH may still delete it (220 refuses only the
    -- client), and 187 then frees the slot -- so the re-book path this row exists for is still
    -- reachable, and is exercised that way (integration review IR-11).
    x := x || ' / coach_delete=' || pg_temp.run_as(K, format('delete from public.coaching_calls where id=%L returning 1', call_new));
  end if;
  insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status)
    values (M, K, 'a2200000-0000-0000-0000-0000000005a1', now()+interval '2 days', 'scheduled') returning id::text into r2;
  r  := pg_temp.aw(M, 'coaching', 'book_session', 15, 'call', r2, 'book:a2200000-0000-0000-0000-0000000005a1');
  -- re-review RR-4: the slot must really have been freed (the client's own delete, or the coach's).
  insert into res values ('DR2 delete a booked call and re-book the same slot: book_session does not pay again',
    r = 'ok:0' and pg_temp.life(M) = l0 and (x = 'ok:1' or x like '%coach_delete=ok:1'), 'delete='||x||' award='||r);
  x  := pg_temp.run_as(M, format('delete from public.challenge_participants where user_id=%L and challenge_id=%L returning 1', M, CH));
  r2 := pg_temp.run_as(M, format('insert into public.challenge_participants(challenge_id,user_id,current_progress) values (%L,%L,0) returning 1', CH, M));
  r  := pg_temp.aw(M, 'challenges', 'challenge_join', 25, 'challenge', CH::text, 'challenge_join:'||CH);
  insert into res values ('DR3 leave and re-join a challenge: challenge_join does not pay again', r = 'ok:0' and pg_temp.life(M) = l0, 'delete='||x||' rejoin='||r2||' award='||r);
  x  := pg_temp.run_as(M, format('delete from public.habit_logs where habit_id=%L returning 1', hab));
  insert into public.habit_logs(habit_id,user_id,logged_date,completed) values (hab, M, (now() at time zone 'UTC')::date, true);
  r  := pg_temp.aw(M, 'habits', 'habit_complete', 5, 'habit', hab::text, 'habit:'||hab||':'||pg_temp.d(0));
  insert into res values ('DR4 delete and re-log today''s habit: habit_complete does not pay again', r = 'ok:0' and pg_temp.life(M) = l0, 'delete='||x||' award='||r);

  -- T totals stay the sum of the events
  select ((select lifetime_score from public.user_scores where user_id=M) = greatest(0,(select sum(points) from public.score_events where user_id=M))
     and (select current_cycle_score from public.user_scores where user_id=M) = (select score from public.score_cycles where user_id=M and period=to_char(now(),'YYYY-MM')))::int
    into strict n;
  insert into res values ('T01 lifetime = the sum of the member''s events, cycle = this period''s row', n = 1, 'consistent='||n);
  -- T02 (Phase 5 integration, SEC-027): the rule table is the server's -- read only by the SECURITY
  -- DEFINER award/penalty functions; no member reads it and no blanket read policy exists.
  r := pg_temp.run_as(M, 'select count(*)::text from public.score_rules');
  insert into res values ('T02 a member cannot read score_rules (no USING (true) policy; definers read it)', r like '42501%', r);
end $$;

-- ============================================================================================
-- 236 · minimum app build (OFF by default)
-- ============================================================================================
do $$
declare
  M  constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  r text; r2 text; r3 text; l0 int;
begin
  r := pg_temp.run_anon('select enforced::text from public.app_version_policy()');
  r2 := pg_temp.run_as(M, 'select enforced::text from public.app_version_policy()', '{"x-app-build":"7"}');
  insert into res values ('V01 a signed-in app reads the version policy (anon: no EXECUTE, 122); it is OFF by default', r like '42501%' and r2 = 'ok:false', r||' / '||r2);
  r := pg_temp.run_as(M, 'select your_build::text from public.app_version_policy()', '{"x-app-build":"7"}');
  r2 := pg_temp.run_as(M, 'select coalesce(your_build::text,''none'') from public.app_version_policy()', '{"x-app-build":"7abc"}');
  insert into res values ('V02 the server reads the app''s x-app-build header; a malformed one is no build', r = 'ok:7' and r2 = 'ok:none', r||' / '||r2);
  l0 := pg_temp.life(M);
  r := pg_temp.aw(M, 'coaching', 'message_coach', 5, null, null, 'message_coach:'||pg_temp.d(1));
  insert into res values ('V03 OFF: an app that sends no build still scores (positive control)', r = 'ok:5', r);
  r := pg_temp.run_as(M, 'update public.app_release_policy set enforced = true, min_supported_build = 1 returning 1');
  r2 := pg_temp.run_as(M, 'insert into public.app_release_policy(id) values (false) returning 1');
  insert into res values ('V04 a member cannot change the version policy', r not like 'ok:1%' and r2 not like 'ok:1%', r||' / '||r2);
  -- V04b (Phase 5 integration, SEC-027 "no blanket read policy"): the table itself is not member-readable;
  -- the app reads the policy only through app_version_policy() (SECURITY DEFINER), which still answers.
  r := pg_temp.run_as(M, 'select count(*)::text from public.app_release_policy');
  r2 := pg_temp.run_as(M, 'select enforced::text from public.app_version_policy()', '{"x-app-build":"7"}');
  insert into res values ('V04b the release-policy table is not member-readable; app_version_policy() still answers', r like '42501%' and r2 = 'ok:false', r||' / '||r2);
  -- the owner turns it on (service path)
  begin
    update public.app_release_policy set enforced = true, min_supported_build = 5;
  exception when others then null; end;
  r  := pg_temp.aw(M, 'nutrition', 'water_goal', 10, null, null, 'water:'||pg_temp.d(1), '{"x-app-build":"4"}');
  r2 := pg_temp.aw(M, 'nutrition', 'water_goal', 10, null, null, 'water:'||pg_temp.d(1));
  r3 := pg_temp.run_as(M, $q$select public.penalize_points('workouts','idle_penalty',5,null)::text$q$, '{"x-app-build":"abc"}');
  insert into res values ('V05 ON (min 5): build 4, no build, a malformed build are refused with PT426', r like 'PT426%' and r2 like 'PT426%' and r3 like 'PT426%', r||' / '||r2||' / '||r3);
  r := pg_temp.aw(M, 'nutrition', 'water_goal', 10, null, null, 'water:'||pg_temp.d(1), '{"x-app-build":"5"}');
  insert into res values ('V06 ON (min 5): build 5 scores (positive control)', r = 'ok:10', r);
  r := pg_temp.run_as(M, 'select (enforced and min_supported_build = 5 and not supported)::text from public.app_version_policy()', '{"x-app-build":"4"}');
  insert into res values ('V07 the policy tells an old build it is unsupported (the app''s upgrade prompt)', r = 'ok:true', r);
  begin
    update public.app_release_policy set enforced = true, min_supported_build = null;
  exception when others then null; end;
  r := pg_temp.aw(M, 'coaching', 'message_coach', 5, null, null, 'message_coach:'||pg_temp.d(-1));
  insert into res values ('V08 ON with no threshold set is still a no-op', r = 'ok:5', r);
  begin
    update public.app_release_policy set enforced = false, min_supported_build = null;
  exception when others then null; end;
end $$;

-- ============================================================================================
-- 238 · daily_scores
-- ============================================================================================
do $$
declare
  M  constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  K  constant uuid := 'a2200000-0000-0000-0000-0000000000c1';
  r text; r2 text; r3 text; x text;
  today text := pg_temp.d(0);
begin
  -- history row (as before 238) is left alone
  insert into public.daily_scores(user_id,score_date,workout_points,total_score) values (M, (now() at time zone 'UTC')::date - 400, 30, 30);
  -- D01 REVIEW_3 D9: own total 999999, shown to the coach
  r := pg_temp.run_as(M, format($q$insert into public.daily_scores(user_id,score_date,total_score) values (%L,%L,999999) returning total_score::text$q$, M, today));
  select coalesce(max(total_score)::text,'none') into x from public.daily_scores where user_id=M and score_date=today::date;
  insert into res values ('D01 a member cannot write its own daily total (999999) (D9)', r like '23514%' and x='none', r||' stored='||x);
  -- D02 a component above the app's maximum
  r := pg_temp.run_as(M, format($q$insert into public.daily_scores(user_id,score_date,workout_points,total_score) values (%L,%L,31,31) returning 1$q$, M, today));
  insert into res values ('D02 a component above the app''s own maximum (workout 31 > 30) is refused', r like '23514%', r);
  -- D03 a back-dated or future day
  r  := pg_temp.run_as(M, format($q$insert into public.daily_scores(user_id,score_date,workout_points,total_score) values (%L,'2020-01-01',30,30) returning 1$q$, M));
  r2 := pg_temp.run_as(M, format($q$insert into public.daily_scores(user_id,score_date,workout_points,total_score) values (%L,%L,30,30) returning 1$q$, M, pg_temp.d(4)));
  insert into res values ('D03 a member writes only (about) today''s row: 2020 and +4 days refused', r like '42501%' and r2 like '42501%', r||' / '||r2);
  -- D04 positive: ScoreService._updatePointsOf's exact upsert, twice (the second merges)
  r := pg_temp.run_as(M, format($q$insert into public.daily_scores(user_id,score_date,workout_points,nutrition_points,habits_points,checkin_points,community_points,total_score,updated_at)
        values (%L,%L,30,0,0,0,0,30,now()) on conflict (user_id,score_date) do update set workout_points=excluded.workout_points, nutrition_points=excluded.nutrition_points, habits_points=excluded.habits_points, checkin_points=excluded.checkin_points, community_points=excluded.community_points, total_score=excluded.total_score, updated_at=excluded.updated_at returning total_score::text$q$, M, today));
  r2 := pg_temp.run_as(M, format($q$insert into public.daily_scores(user_id,score_date,workout_points,nutrition_points,habits_points,checkin_points,community_points,total_score,updated_at)
        values (%L,%L,30,30,20,10,10,100,now()) on conflict (user_id,score_date) do update set workout_points=excluded.workout_points, nutrition_points=excluded.nutrition_points, habits_points=excluded.habits_points, checkin_points=excluded.checkin_points, community_points=excluded.community_points, total_score=excluded.total_score, updated_at=excluded.updated_at returning total_score::text$q$, M, today));
  insert into res values ('D04 the app''s daily-score upsert still works, up to the full 100 (positive control)', r = 'ok:30' and r2 = 'ok:100', r||' / '||r2);
  -- D05 the total must be the components' sum
  r := pg_temp.run_as(M, format($q$update public.daily_scores set total_score = 100000 where user_id=%L and score_date=%L returning 1$q$, M, today));
  insert into res values ('D05 a total that is not the sum of the components is refused', r like '23514%', r);
  -- D06 rewriting an old day
  r := pg_temp.run_as(M, format($q$update public.daily_scores set workout_points = 0, total_score = 0 where user_id=%L and score_date < %L::date - 30 returning 1$q$, M, today));
  insert into res values ('D06 a member cannot rewrite an old day''s row', r like '42501%', r);
  r := pg_temp.run_as(M, format($q$update public.daily_scores set score_date = %L::date - 1 where user_id=%L and score_date < %L::date - 30 returning 1$q$, today, M, today));
  insert into res values ('D08 a member cannot move an old day''s row into the window (to yesterday)', r like '42501%', r);
  -- D07 the coach still reads it, and the history row is untouched
  r := pg_temp.run_as(K, format($q$select total_score::text from public.daily_scores where user_id=%L and score_date=%L$q$, M, today));
  select count(*)::text into x from public.daily_scores where user_id=M and score_date < today::date - 30 and total_score=30;
  select x||'/'||coalesce(string_agg(conname||'='||convalidated, ','), 'no-constraints') into x from pg_constraint
   where conrelid = 'public.daily_scores'::regclass and contype = 'c';
  insert into res values ('D07 the coach still reads today''s score; the history row stands; the bounds are NOT VALID (existing rows are not re-checked)', r = 'ok:100' and x like '1/%' and x like '%=false%' and x not like '%=true%', r||' history='||x);
end $$;

-- ============================================================================================
-- 239 · challenge participation
-- ============================================================================================
do $$
declare
  M  constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  M2 constant uuid := 'a2200000-0000-0000-0000-0000000000a2';
  CH  constant uuid := 'a2200000-0000-0000-0000-00000000cc01';
  CH2 constant uuid := 'a2200000-0000-0000-0000-00000000cc02';
  r text; r2 text; r3 text; x text;
begin
  delete from public.challenge_participants where user_id = M2;
  r := pg_temp.run_as(M2, format($q$insert into public.challenge_participants(challenge_id,user_id,current_progress) values (%L,%L,10000) returning 1$q$, CH2, M2));
  insert into res values ('J01 a member cannot join a challenge already at its target (X03)', r like '42501%', r);
  r := pg_temp.run_as(M2, format($q$insert into public.challenge_participants(challenge_id,user_id,current_progress,joined_at) values (%L,%L,0,'2020-01-01') returning joined_at::date::text$q$, CH2, M2));
  insert into res values ('J02 the app''s join (progress 0) works and joined_at is the server''s', r = 'ok:'||(now()::date)::text, r);
  r  := pg_temp.run_as(M2, format($q$update public.challenge_participants set current_progress='NaN' where user_id=%L returning 1$q$, M2));
  r2 := pg_temp.run_as(M2, format($q$update public.challenge_participants set current_progress=-5 where user_id=%L returning 1$q$, M2));
  r3 := pg_temp.run_as(M2, format($q$update public.challenge_participants set current_progress='Infinity' where user_id=%L returning 1$q$, M2));
  insert into res values ('J03 progress is a finite non-negative number (NaN passes every >= target check)', r like '23514%' and r2 like '23514%' and r3 like '23514%', r||' / '||r2||' / '||r3);
  r := pg_temp.run_as(M2, format($q$update public.challenge_participants set challenge_id=%L where user_id=%L returning 1$q$, CH, M2));
  r2 := pg_temp.run_as(M2, format($q$update public.challenge_participants set joined_at='2020-01-01' where user_id=%L returning joined_at::date::text$q$, M2));
  insert into res values ('J04 a participation is not moved to another challenge, and its join time is fixed', r like '42501%' and r2 = 'ok:'||(now()::date)::text, r||' / '||r2);
  r := pg_temp.run_as(M2, format($q$insert into public.challenge_participants(challenge_id,user_id,current_progress) values (%L,%L,3) on conflict (challenge_id,user_id) do update set current_progress = excluded.current_progress returning current_progress::text$q$, CH2, M2));
  insert into res values ('J05 updateProgress''s upsert on an existing participation still works (positive control)', r = 'ok:3', r);
end $$;

-- ============================================================================================
-- 240 · workout_logs follow the server-owned session (review R3-8)
-- ============================================================================================
do $$
declare
  W  constant uuid := 'a2200000-0000-0000-0000-0000000000a3';
  W2 constant uuid := 'a2200000-0000-0000-0000-0000000000a4';
  M  constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  S1 constant uuid := 'a2200000-0000-0000-0000-00000000d101';
  S2 constant uuid := 'a2200000-0000-0000-0000-00000000d102';
  S3 constant uuid := 'a2200000-0000-0000-0000-00000000d103';
  -- workout_service.dart logWorkout's exact insert (the app writes completed_at itself)
  ins constant text := $q$insert into public.workout_logs(user_id,workout_title,duration_minutes,calories_burned,category,notes,completed_at)
                           values (%L,%L,%s,160,'Strength','','2020-01-01T00:00:00Z') returning 1$q$;
  -- WorkoutSessionManager.completeSession's update
  fin constant text := $q$update public.workout_sessions set status='completed', completed_at=now(), duration_seconds=1200, idle_seconds=0, calories_burned=160 where id=%L returning 1$q$;
  r text; r2 text; x text; n int;
begin
  insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,started_at)
    values (S1, W, 'wk-a', 'Legs', 'in_progress', now()-interval '20 minutes');
  -- WL1/WL2/WL6 the app's finish order: logWorkout while the session is open (twice: a double tap), then completeSession
  r  := pg_temp.run_as(W, format(ins, W, 'Legs', 600));
  r2 := pg_temp.run_as(W, format(ins, W, 'Legs', 600));
  x  := pg_temp.run_as(W, format(fin, S1));
  select count(*) into n from public.workout_logs where user_id=W;
  select string_agg(coalesce(to_jsonb(l)->>'session_id','NULL')||'@'||(l.completed_at > now() - interval '1 minute')||'/'||l.duration_minutes, ',') into x
    from public.workout_logs l where l.user_id=W;
  insert into res values ('WL1 the app''s finish files ONE log bound to its session, at the server''s time', n = 1 and x like S1::text||'@true/%', r||' / '||r2||' logs='||n||' '||coalesce(x,'none'));
  insert into res values ('WL2 a second logWorkout for the same session (double tap / retry) files nothing more, without an error the app would read as unfiled', n = 1 and r2 like 'ok:%', 'logs='||n||' second='||r2);
  insert into res values ('WL6 the logged duration is capped at the session''s server-measured minutes (600 sent, 20 elapsed)', x like '%/20' or x like '%/19', coalesce(x,'none'));
  -- WL3 the log write failed (nothing filed) but the session completed: the server files it
  insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,started_at)
    values (S2, W, 'wk-b', 'Arms', 'in_progress', now()-interval '10 minutes');
  x := pg_temp.run_as(W, format(fin, S2));
  select count(*) into n from public.workout_logs l where l.user_id=W and to_jsonb(l)->>'session_id' = S2::text;
  insert into res values ('WL3 a session completed without the app''s log still gets exactly one log, from the server', n = 1, x||' logs_for_session='||n);
  -- WL4 Finish pressed again after completion: the log is a retry and files nothing
  r := pg_temp.run_as(W, format(ins, W, 'Arms', 10));
  select count(*) into n from public.workout_logs where user_id=W;
  insert into res values ('WL4 a retried logWorkout after the session completed files nothing more', n = 2, r||' logs='||n);
  -- WL5 a filed log is not rewritten
  r := pg_temp.run_as(W, format('update public.workout_logs set duration_minutes=9999 where user_id=%L returning 1', W));
  select max(duration_minutes) into n from public.workout_logs where user_id=W;
  insert into res values ('WL5 a member cannot rewrite a filed log (duration 9999)', n < 9999 and r not like 'ok:1%', r||' max='||n);
  -- WL7 a client cannot bind its log to another session (here: another member's)
  insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,started_at)
    values (S3, W, 'wk-c', 'Core', 'in_progress', now()-interval '5 minutes');
  r := pg_temp.run_as(W, format($q$insert into public.workout_logs(user_id,workout_title,duration_minutes,session_id) values (%L,'Core',5,(select id from public.workout_sessions where user_id=%L limit 1)) returning coalesce(session_id::text,'NULL')$q$, W, M));
  insert into res values ('WL7 the server names the session a log records (a client-sent session_id is replaced)', r = 'ok:'||S3::text, r);
  -- WL10 with no open session, a client-sent session_id is still not the client's to name
  x := pg_temp.run_as(W, format(fin, S3));
  r := pg_temp.run_as(W2, format($q$insert into public.workout_logs(user_id,workout_title,duration_minutes,session_id) values (%L,'Steal',5,%L) returning coalesce(session_id::text,'NULL')$q$, W2, S1));
  insert into res values ('WL10 with no open session a client cannot bind its log to any session (here another member''s)', r = 'ok:NULL' or r like '42501%', r);
  -- WL8 / WL9 positive controls: the member reads its logs; a member with no session still files (S-07: owner)
  r := pg_temp.run_as(W, 'select count(*)::text from public.workout_logs');
  r2 := pg_temp.run_as(W2, format(ins, W2, 'Walk', 30));
  insert into res values ('WL8 the member reads its own logs (positive control)', r = 'ok:3', r);
  insert into res values ('WL9 a session-less log is still accepted, as before (owner decision S-07; positive control)', r2 = 'ok:1', r2);
end $$;

-- ============================================================================================
-- 235 · score tables are the server's (last: the TRUNCATE probe would empty them)
-- ============================================================================================
do $$
declare
  M  constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  r text; x text; n int;
begin
  select string_agg(t||':'||p, ',') into x
    from unnest(array['score_events','score_cycles','user_scores','user_badges','badges']) t,
         unnest(array['INSERT','UPDATE','DELETE','TRUNCATE','TRIGGER','REFERENCES']) p,
         unnest(array['anon','authenticated']) g
   where has_table_privilege(g, 'public.'||t, p);
  insert into res values ('S01 no client role holds a write privilege on a server-owned score table (P4-17)', x is null, coalesce(x,'none'));
  r := pg_temp.run_as(M, 'select count(*)::text from public.score_events');
  insert into res values ('S02 a member still reads its own events (positive control)', r <> 'ok:0' and r like 'ok:%', r);
  r := pg_temp.run_as(M, 'select lifetime_score::text from public.user_scores where user_id = auth.uid()');
  insert into res values ('S03 a member still reads its own score (positive control)', r like 'ok:%' and r <> 'ok:null', r);
  select count(*) into n from public.score_events;
  r := pg_temp.run_as_x(M, 'truncate public.score_events, public.user_scores, public.score_cycles, public.user_badges cascade');
  insert into res values ('S04 a member cannot TRUNCATE the score tables', r like '42501%' and (select count(*) from public.score_events) = n, r);
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
