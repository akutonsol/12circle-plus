-- Migration 202 regression: a set log can be written only into the caller's own session.
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
-- Writes and reads issued as `authenticated` with JWT claims. Every refusal is
-- checked by the table's state (an RLS-filtered UPDATE/DELETE changes 0 rows
-- without an error), and every refusal has a positive control.
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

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

-- A and B are members; K is B's active coach. SA is A's session, SB is B's.
-- B has logged set 'x:s1' in SB.
insert into auth.users(id,email) values
  ('a2020000-0000-0000-0000-0000000202a1','sl-a@local'),
  ('b2020000-0000-0000-0000-0000000202b1','sl-b@local'),
  ('c2020000-0000-0000-0000-0000000202c1','sl-coach@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id='c2020000-0000-0000-0000-0000000202c1';
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ('c2020000-0000-0000-0000-0000000202c1','b2020000-0000-0000-0000-0000000202b1','active','coach');
insert into public.workout_sessions(id,user_id,workout_title,status) values
  ('a2020000-0000-0000-0000-00000202aaaa','a2020000-0000-0000-0000-0000000202a1','A day','in_progress'),
  ('b2020000-0000-0000-0000-00000202bbbb','b2020000-0000-0000-0000-0000000202b1','B day','in_progress');
insert into public.workout_set_logs(id,session_id,user_id,exercise_name,set_number,reps,weight_kg,set_id) values
  ('b2020000-0000-0000-0000-0000020201b1','b2020000-0000-0000-0000-00000202bbbb','b2020000-0000-0000-0000-0000000202b1','Squat',1,5,100,'x:s1'),
  ('a2020000-0000-0000-0000-0000020201a1','a2020000-0000-0000-0000-00000202aaaa','a2020000-0000-0000-0000-0000000202a1','Bench',1,5,60,'y:s1');

do $$
declare
  A constant uuid := 'a2020000-0000-0000-0000-0000000202a1';
  B constant uuid := 'b2020000-0000-0000-0000-0000000202b1';
  K constant uuid := 'c2020000-0000-0000-0000-0000000202c1';
  SA constant uuid := 'a2020000-0000-0000-0000-00000202aaaa';
  SB constant uuid := 'b2020000-0000-0000-0000-00000202bbbb';
  rowB constant uuid := 'b2020000-0000-0000-0000-0000020201b1';
  rowA constant uuid := 'a2020000-0000-0000-0000-0000020201a1';
  r text; n int; w numeric;
begin
  -- R1: A writes a set stamped as A into B's session (B's next set slot).
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,2,%L)', SB, A, 'Squat', 'x:s2'));
  select count(*) into n from public.workout_set_logs where session_id=SB and user_id=A;
  insert into res values ('R1 a member cannot write a set into another member''s session', r like '42501:%' and n=0, 'result='||left(r,70)||' foreign_rows='||n);
  -- R2: …nor occupy the slot B has not logged yet, so B's own save still works.
  select count(*) into n from public.workout_set_logs where session_id=SB and set_id='x:s2';
  insert into res values ('R2 the member''s next set slot stays free', n=0, 'rows_in_slot='||n);
  -- R3: A writes a row stamped as B (into B's session).
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,3,%L)', SB, B, 'Squat', 'x:s3'));
  select count(*) into n from public.workout_set_logs where session_id=SB and set_id='x:s3';
  insert into res values ('R3 a member cannot write a set owned by another member (unchanged; a guard)', r like '42501:%' and n=0, 'result='||left(r,70)||' rows='||n);
  -- R4: A writes a set with no session.
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (null,%L,%L,1,%L)', A, 'Row', 'z:s1'));
  select count(*) into n from public.workout_set_logs where user_id=A and session_id is null;
  insert into res values ('R4 a signed-in member cannot write a set with no session', r like '42501:%' and n=0, 'result='||left(r,70)||' rows='||n);
  -- R5: a second insert route into B's session (ON CONFLICT on id never fires, so this is an insert).
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,4,%L) on conflict (id) do update set reps=excluded.reps', SB, A, 'Squat', 'x:s4'));
  select count(*) into n from public.workout_set_logs where session_id=SB and user_id=A;
  insert into res values ('R5 a second insert route (on conflict id) cannot write into another member''s session', r like '42501:%' and n=0, 'result='||left(r,70)||' foreign_rows='||n);
  -- R6: A cannot read B's set logs (A is not B's coach).
  n := pg_temp.sees(A, format('public.workout_set_logs where user_id=%L', B));
  insert into res values ('R6 a member cannot read another member''s set logs (unchanged; a guard)', n=0, 'A_sees_B_rows='||n);
  -- R7: A cannot change B's set log.
  r := pg_temp.run_as(A, format('update public.workout_set_logs set weight_kg=999 where id=%L', rowB));
  select weight_kg into w from public.workout_set_logs where id=rowB;
  insert into res values ('R7 a member cannot modify another member''s set log (unchanged; a guard)', w=100, 'result='||left(r,40)||' weight='||w);
  -- R8: A cannot delete B's set log.
  r := pg_temp.run_as(A, format('delete from public.workout_set_logs where id=%L', rowB));
  select count(*) into n from public.workout_set_logs where id=rowB;
  insert into res values ('R8 a member cannot delete another member''s set log (unchanged; a guard)', n=1, 'result='||left(r,40)||' still_there='||n);
  -- R9: A cannot move its own set into B's session (120 already refuses; kept as a guard).
  r := pg_temp.run_as(A, format('update public.workout_set_logs set session_id=%L where id=%L', SB, rowA));
  select count(*) into n from public.workout_set_logs where id=rowA and session_id=SA;
  insert into res values ('R9 a member cannot move its own set into another member''s session', r<>'ok' and n=1, 'result='||left(r,60)||' still_in_SA='||n);

  -- R10: B's ACTIVE COACH (who can read SB, 100) writes a set stamped as itself into SB.
  -- This is the case that needs the owner predicate, not just visibility.
  r := pg_temp.run_as(K, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,5,%L)', SB, K, 'Squat', 'x:s5'));
  select count(*) into n from public.workout_set_logs where session_id=SB and user_id=K;
  insert into res values ('R10 the member''s coach cannot write a set into the member''s session', r like '42501:%' and n=0, 'result='||left(r,70)||' coach_rows='||n);
  -- R11: the real upsert conflict target aimed at B's existing row (unchanged; a guard: the
  -- existing row already fails the UPDATE USING clause).
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,1,%L) on conflict (session_id,set_id) where set_id is not null do update set weight_kg=999', SB, A, 'Squat', 'x:s1'));
  select weight_kg into w from public.workout_set_logs where id=rowB;
  insert into res values ('R11 an upsert on (session_id, set_id) cannot overwrite another member''s set (unchanged; a guard)', r<>'ok' and w=100, 'result='||left(r,60)||' weight='||w);

  -- Positive controls.
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,set_id) values (%L,%L,%L,2,5,62.5,%L)', SA, A, 'Bench', 'y:s2'));
  select count(*) into n from public.workout_set_logs where session_id=SA and set_id='y:s2';
  insert into res values ('K1 a member logs a set in its own session', r='ok' and n=1, 'result='||r||' rows='||n);
  r := pg_temp.run_as(A, format('update public.workout_set_logs set weight_kg=65 where id=%L', rowA));
  select weight_kg into w from public.workout_set_logs where id=rowA;
  insert into res values ('K2 a member updates its own set (the app''s update-then-insert)', r='ok' and w=65, 'result='||r||' weight='||w);
  r := pg_temp.run_as(A, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,3,%L) on conflict (id) do nothing', SA, A, 'Bench', 'y:s3'));
  select count(*) into n from public.workout_set_logs where session_id=SA and set_id='y:s3';
  insert into res values ('K3 an upsert into the member''s own session works', r='ok' and n=1, 'result='||r||' rows='||n);
  n := pg_temp.sees(A, format('public.workout_set_logs where session_id=%L', SA));
  insert into res values ('K4 a member reads its own set logs', n=3, 'A_sees='||n);
  n := pg_temp.sees(K, format('public.workout_set_logs where session_id=%L', SB));
  insert into res values ('K5 the member''s active coach still reads its set logs (100)', n=1, 'coach_sees='||n);
  r := pg_temp.run_as(A, format('delete from public.workout_set_logs where session_id=%L and set_id=%L', SA, 'y:s3'));
  select count(*) into n from public.workout_set_logs where session_id=SA and set_id='y:s3';
  insert into res values ('K6 a member deletes its own set log', r='ok' and n=0, 'result='||r||' rows='||n);
  r := pg_temp.run_as(B, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (%L,%L,%L,2,%L)', SB, B, 'Squat', 'x:s2'));
  select count(*) into n from public.workout_set_logs where session_id=SB and set_id='x:s2' and user_id=B;
  insert into res values ('K7 the session''s owner logs the slot the other member tried to take', r='ok' and n=1, 'result='||r||' rows='||n);
  begin
    set local role service_role;
    insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,set_id) values (SB, B, 'Squat', 9, 'x:s9');
    reset role;
    r := 'ok';
  exception when others then r := sqlstate; reset role; end;
  insert into res values ('K8 the service path (service_role) is unchanged', r='ok', 'result='||r);
end $$;

select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
rollback;
