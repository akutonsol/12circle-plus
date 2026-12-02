-- R-Z2-01 regression: the I-WRK-01 live fixture's exact writes, replayed locally
-- against migration 202's set-log ownership rule. LOCAL REPLAY only (loopback
-- scratch DB). One transaction, always ROLLED BACK. Writes issued as
-- `authenticated` with JWT claims, exactly as the fixture identity's REST calls
-- (apps/mobile/integration_test/wrk01_progression_live_test.dart).
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion. `OBS|…` lines are
-- observations, not assertions.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

create function pg_temp.run_as(u uuid, stmt text) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; r := 'ok'; exception when others then r := sqlstate || ':' || sqlerrm; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

create function pg_temp.sees(u uuid, q text) returns int language plpgsql as $$
declare n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  execute 'select count(*) from ' || q into n;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return n;
end $$;

-- V stands in for the fixture identity (the dedicated p1-wrk01-probe on QA); EX is the run's exercise.
insert into auth.users(id,email) values ('e2020000-0000-0000-0000-000000020ee1','wrk01-victim@local')
on conflict (id) do nothing;

do $$
declare
  V constant uuid := 'e2020000-0000-0000-0000-000000020ee1';
  EX constant text := 'WRK01-PROBE-local-1';
  r text; n int; sid uuid; i int; mig202 boolean;
  w numeric[] := array[60.0,57.5,55.0,52.5]; reps int[] := array[10,8,6,4];
  at timestamptz[] := array['2026-08-01T10:00:00Z','2026-08-08T10:00:00Z','2026-08-15T10:00:00Z','2026-08-15T11:30:00Z']::timestamptz[];
begin
  select exists(select 1 from pg_policies where schemaname='public' and tablename='workout_set_logs'
    and policyname='users manage own set logs' and with_check is not null and with_check like '%workout_sessions%') into mig202;
  insert into res values ('OBS 202 present in this replay', true, 'mig202='||mig202);

  -- OLD fixture: a set with no session (the pre-R-Z2-01 seed).
  r := pg_temp.run_as(V, format('insert into public.workout_set_logs(user_id,exercise_name,set_number,reps,weight_kg,logged_at,set_id,completed) values (%L,%L,1,10,60,%L,%L,true)', V, EX, at[1], EX||':s1'));
  insert into res values ('F0 the OLD fixture insert (no session) is refused under 202, accepted without it',
    case when mig202 then r like '42501:%' else r = 'ok' end, 'mig202='||mig202||' result='||left(r,60));
  perform set_config('request.jwt.claims', '', true);
  delete from public.workout_set_logs where exercise_name=EX;

  -- The fixture identity may already hold an active session (another suite's, or a
  -- leftover): the fixture must not need the one in_progress slot (103).
  perform set_config('request.jwt.claims', '', true);
  insert into public.workout_sessions(user_id,workout_title,status) values (V,'someone-elses-active','in_progress');
  -- NEW fixture: the run's own (terminal) session, then four linked sets (descending weights).
  r := pg_temp.run_as(V, format('insert into public.workout_sessions(user_id,workout_title,status) values (%L,%L,%L)', V, EX, 'abandoned'));
  select id into sid from public.workout_sessions where user_id=V and workout_title=EX;
  insert into res values ('F1 the fixture creates its own run-scoped session even while the identity holds an active one', r='ok' and sid is not null, 'result='||left(r,40));
  for i in 1..4 loop
    r := pg_temp.run_as(V, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,logged_at,set_id,completed) values (%L,%L,%L,%s,%s,%s,%L,%L,true)', sid, V, EX, i, reps[i], w[i], at[i], EX||':s'||i));
    exit when r <> 'ok';
  end loop;
  n := pg_temp.sees(V, format('public.workout_set_logs where user_id=%L and exercise_name=%L and session_id=%L', V, EX, sid));
  insert into res values ('F2 all four fixture sets are written, each linked to that session', r='ok' and n=4, 'result='||left(r,60)||' linked='||n);
  -- The progression read path (getExerciseProgression selects by user + exercise).
  n := pg_temp.sees(V, format('public.workout_set_logs where user_id=%L and exercise_name=%L', V, EX));
  insert into res values ('F3 the read path still sees the four rows', n=4, 'rows='||n);
  -- Coupling with the security suite's d15 B-3 check (the same identity as a Viewer
  -- "reads 0 row-level sessions"): while the fixture exists, its owner reads 1.
  n := pg_temp.sees(V, 'public.workout_sessions');
  insert into res values ('OBS while the fixture exists its identity reads its own session', true, 'sessions_visible='||n);
  -- Cleanup, as the fixture identity: set logs by exercise, then the session.
  r := pg_temp.run_as(V, format('delete from public.workout_set_logs where user_id=%L and exercise_name=%L', V, EX));
  r := r || '/' || pg_temp.run_as(V, format('delete from public.workout_sessions where user_id=%L and workout_title=%L', V, EX));
  n := pg_temp.sees(V, format('public.workout_set_logs where exercise_name=%L', EX)) + pg_temp.sees(V, format('public.workout_sessions where workout_title=%L', EX));
  insert into res values ('F4 cleanup as the fixture identity leaves no set log and no session', r='ok/ok' and n=0, 'result='||r||' remaining='||n);
  -- Layer B order alone (session first): the sets cascade with it.
  r := pg_temp.run_as(V, format('insert into public.workout_sessions(user_id,workout_title,status) values (%L,%L,%L)', V, EX, 'abandoned'));
  select id into sid from public.workout_sessions where user_id=V and workout_title=EX;
  r := pg_temp.run_as(V, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,logged_at,set_id,completed) values (%L,%L,%L,1,10,60,%L,%L,true)', sid, V, EX, at[1], EX||':s1'));
  r := pg_temp.run_as(V, format('delete from public.workout_sessions where workout_title=%L', EX));
  n := pg_temp.sees(V, format('public.workout_set_logs where exercise_name=%L', EX));
  insert into res values ('F5 deleting the session alone removes its sets (cascade)', r='ok' and n=0, 'result='||r||' sets_left='||n);
  -- No other table was written by the fixture (session triggers are UPDATE-only).
  select count(*) into n from public.notifications where recipient_id=V;
  insert into res values ('F6 the fixture writes no notifications (sessions never updated; weights descend)', n=0, 'notifications='||n);
end $$;

select case when id like 'OBS%' then 'OBS' when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
rollback;
