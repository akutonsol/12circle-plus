-- Migration 243 regression (architecture review R3-11: lifecycle value CHECKs, NOT VALID).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
-- C-rows: an out-of-vocabulary value is refused (23514) on every constrained column -- R3's own
-- st.sql probes first (a client writing 'Active' / a coach writing 'done!'), then the service path.
-- V-rows (positive controls): EVERY value of every set is still accepted, so no code path the
-- migration cites is broken. K-row: the constraints are NOT VALID (old rows unchecked).
-- On 000-242 the C-rows and K-row FAIL (the reproduction); on 000-243 every row PASSes.
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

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

-- Service path, in a subtransaction that is always undone: 'ok/n=<rows>' or '<SQLSTATE>:...'.
create function pg_temp.try_svc(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  begin
    execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
    raise exception using errcode = 'P0V01';          -- undo the probe
  exception
    when sqlstate 'P0V01' then null;
    when others then r := sqlstate || ':' || left(sqlerrm, 70);
  end;
  return r;
end $$;

insert into auth.users(id,email) values
  ('c2220000-0000-0000-0000-0000000000c1','lc-coach@local'),
  ('c2220000-0000-0000-0000-0000000000b1','lc-client@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach'  where id='c2220000-0000-0000-0000-0000000000c1';
update public.user_profiles set role='client' where id='c2220000-0000-0000-0000-0000000000b1';
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status) values ('c2220000-0000-0000-0000-0000000000c1','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;

insert into public.coach_client_relationships(id,coach_id,client_id,status,initiated_by)
  values ('c2220000-0000-0000-0000-00000000cc01','c2220000-0000-0000-0000-0000000000c1','c2220000-0000-0000-0000-0000000000b1','active','coach');
insert into public.coaching_calls(id,coach_id,client_id,scheduled_at,status)
  values ('c2220000-0000-0000-0000-00000000ca01','c2220000-0000-0000-0000-0000000000c1','c2220000-0000-0000-0000-0000000000b1', now()+interval '3 days','scheduled');
insert into public.payments(id,user_id,kind,amount_cents,status)
  values ('c2220000-0000-0000-0000-00000000aa01','c2220000-0000-0000-0000-0000000000b1','package',5000,'pending');
insert into public.subscriptions(id,user_id,kind,status,stripe_subscription_id)
  values ('c2220000-0000-0000-0000-00000000bb01','c2220000-0000-0000-0000-0000000000b1','self_guided','incomplete','sub_lc243');
insert into public.workout_programs(id,coach_id,name) values ('c2220000-0000-0000-0000-00000000dd01','c2220000-0000-0000-0000-0000000000c1','LC program');
insert into public.workout_program_assignments(id,program_id,client_id,coach_id,status)
  values ('c2220000-0000-0000-0000-00000000de01','c2220000-0000-0000-0000-00000000dd01','c2220000-0000-0000-0000-0000000000b1','c2220000-0000-0000-0000-0000000000c1','active');
insert into public.classes(id,coach_id,title,scheduled_at,max_capacity)
  values ('c2220000-0000-0000-0000-00000000ee01','c2220000-0000-0000-0000-0000000000c1','LC class', now()+interval '2 days', 10);
insert into public.class_bookings(id,class_id,user_id,status)
  values ('c2220000-0000-0000-0000-00000000ef01','c2220000-0000-0000-0000-00000000ee01','c2220000-0000-0000-0000-0000000000b1','confirmed');
insert into public.custom_exercises(id,coach_id,name,visibility)
  values ('c2220000-0000-0000-0000-00000000f001','c2220000-0000-0000-0000-0000000000c1','LC exercise','private');

do $$
declare
  K constant uuid := 'c2220000-0000-0000-0000-0000000000c1';
  C constant uuid := 'c2220000-0000-0000-0000-0000000000b1';
  REL constant uuid := 'c2220000-0000-0000-0000-00000000cc01';
  r text; v text; ok boolean; bad text; seen text;
begin
  -- ── C: out-of-vocabulary values are refused ─────────────────────────────────────────────
  -- R3 st.sql probe 1: the client writes 'Active' on its own relationship
  r := pg_temp.run_as(C, format($q$update public.coach_client_relationships set status='Active' where id=%L$q$, REL));
  insert into res values ('C01 a client cannot set its relationship to ''Active'' (R3 st.sql)',
    r like '23514%' or r like '42501%', r);
  update public.coach_client_relationships set status='active' where id=REL;   -- undo, whatever C01 did
  -- R3 st.sql probe 3: the coach writes 'done!' on a call (the coach's update path)
  r := pg_temp.run_as(K, $q$update public.coaching_calls set status='done!' where id='c2220000-0000-0000-0000-00000000ca01'$q$);
  insert into res values ('C02 a coach cannot set a call to ''done!'' (R3 st.sql)', r like '23514%', r);
  -- every constraint, on the service path (no RLS / trigger can be what refuses it)
  r := pg_temp.try_svc($q$update public.coach_client_relationships set status='ended' where id='c2220000-0000-0000-0000-00000000cc01'$q$);
  insert into res values ('C03 relationship status outside the set is refused', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.coach_client_relationships set status='cancelled', cancelled_by='hacker' where id='c2220000-0000-0000-0000-00000000cc01'$q$);
  insert into res values ('C04 relationship cancelled_by outside the set is refused', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.coaching_calls set status='done' where id='c2220000-0000-0000-0000-00000000ca01'$q$);
  insert into res values ('C06 call status outside the set is refused', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.payments set status='refunded_manually' where id='c2220000-0000-0000-0000-00000000aa01'$q$);
  insert into res values ('C07 payment status outside the set is refused', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.payments set kind='gift' where id='c2220000-0000-0000-0000-00000000aa01'$q$);
  insert into res values ('C08 payment kind outside the set is refused', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.subscriptions set status='cancelled' where id='c2220000-0000-0000-0000-00000000bb01'$q$);
  insert into res values ('C09 subscription status outside Stripe''s enum is refused (incl. the ''cancelled'' spelling)', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.subscriptions set kind='lifetime' where id='c2220000-0000-0000-0000-00000000bb01'$q$);
  insert into res values ('C10 subscription kind outside the set is refused', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.workout_program_assignments set status='whatever' where id='c2220000-0000-0000-0000-00000000de01'$q$);
  insert into res values ('C11 assignment status outside the set is refused (R3 st.sql probe 4)', r like '23514%', r);
  r := pg_temp.try_svc($q$update public.class_bookings set status='maybe' where id='c2220000-0000-0000-0000-00000000ef01'$q$);
  insert into res values ('C12 class booking status outside the set is refused', r like '23514%' or r like '42501%', r);
  r := pg_temp.try_svc($q$update public.custom_exercises set submission_status='sure' where id='c2220000-0000-0000-0000-00000000f001'$q$);
  insert into res values ('C13 exercise submission_status outside the set is refused', r like '23514%', r);

  -- ── V: every value in every set is still accepted (positive controls) ─────────────────────
  ok := true; bad := '';
  foreach v in array array['pending','active','rejected','cancelled','suspended'] loop
    r := pg_temp.try_svc(format($q$update public.coach_client_relationships set status=%L where id=%L$q$, v, REL));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V01 every relationship status is accepted', ok, coalesce(nullif(bad,''),'all ok'));
  ok := true; bad := '';
  foreach v in array array['client','coach','platform','system','billing'] loop
    r := pg_temp.try_svc(format($q$update public.coach_client_relationships set status='cancelled', cancelled_by=%L where id=%L$q$, v, REL));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V02 every cancelled_by value is accepted', ok, coalesce(nullif(bad,''),'all ok'));
  ok := true; bad := '';
  foreach v in array array['scheduled','completed','cancelled','no_show'] loop
    r := pg_temp.try_svc(format($q$update public.coaching_calls set status=%L where id='c2220000-0000-0000-0000-00000000ca01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V03 every call status is accepted', ok, coalesce(nullif(bad,''),'all ok'));
  ok := true; bad := '';
  foreach v in array array['pending','paid','failed'] loop
    r := pg_temp.try_svc(format($q$update public.payments set status=%L where id='c2220000-0000-0000-0000-00000000aa01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  foreach v in array array['event_ticket','package'] loop
    r := pg_temp.try_svc(format($q$update public.payments set kind=%L where id='c2220000-0000-0000-0000-00000000aa01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V04 every payment status and kind is accepted', ok, coalesce(nullif(bad,''),'all ok'));
  ok := true; bad := '';
  foreach v in array array['incomplete','incomplete_expired','trialing','active','past_due','canceled','unpaid','paused'] loop
    r := pg_temp.try_svc(format($q$update public.subscriptions set status=%L where id='c2220000-0000-0000-0000-00000000bb01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  foreach v in array array['coach','coach_plan','self_guided','ai_guided','package_monthly'] loop
    r := pg_temp.try_svc(format($q$update public.subscriptions set kind=%L where id='c2220000-0000-0000-0000-00000000bb01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V05 every Stripe subscription status and every kind is accepted', ok, coalesce(nullif(bad,''),'all ok'));
  ok := true; bad := '';
  -- 'superseded': generate_client_plan (048/052/077/121) supersedes the active assignment (review IR-1).
  foreach v in array array['active','replaced','superseded'] loop
    r := pg_temp.try_svc(format($q$update public.workout_program_assignments set status=%L where id='c2220000-0000-0000-0000-00000000de01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  foreach v in array array['confirmed','waitlisted','cancelled'] loop
    r := pg_temp.try_svc(format($q$update public.class_bookings set status=%L where id='c2220000-0000-0000-0000-00000000ef01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  foreach v in array array['pending','approved','rejected'] loop
    r := pg_temp.try_svc(format($q$update public.custom_exercises set submission_status=%L where id='c2220000-0000-0000-0000-00000000f001'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V06 every assignment, class booking and submission status is accepted', ok, coalesce(nullif(bad,''),'all ok'));
  -- V06b (review IR-1): every status literal a database function writes to workout_program_assignments
  -- (pg_proc bodies, "workout_program_assignments set status='<v>'") is accepted by the 243 CHECK.
  ok := true; bad := ''; seen := '';
  -- re-review RR-3: an optional public. prefix and table alias are matched, and the row cannot pass
  -- vacuously -- the found set must include generate_client_plan's 'superseded'.
  for v in select distinct m[1] from pg_proc p,
             regexp_matches(p.prosrc, '(?:public\.)?workout_program_assignments(?:\s+(?:as\s+)?[a-z_]+)?\s+set\s+status\s*=\s*''([a-z_]+)''', 'gi') m
           where p.pronamespace = 'public'::regnamespace loop
    seen := seen||v||' ';
    r := pg_temp.try_svc(format($q$update public.workout_program_assignments set status=%L where id='c2220000-0000-0000-0000-00000000de01'$q$, v));
    if r <> 'ok/n=1' then ok := false; bad := bad||v||'='||r||' '; end if;
  end loop;
  insert into res values ('V06b every assignment status a database function writes is accepted (generate_client_plan: superseded)',
    ok and seen like '%superseded %', coalesce(nullif(bad,''),'all ok')||' found='||seen);
  -- V07: the app's own shapes, signed in (coach declines, client cancels coaching, client cancels a call)
  r := pg_temp.run_as(C, format($q$update public.coach_client_relationships set status='cancelled', cancel_reason='moving' where id=%L and status='active'$q$, REL));
  insert into res values ('V07 the client''s cancelCoach still works (cancelled, server labels cancelled_by)',
    r = 'ok/n=1' and (select cancelled_by from public.coach_client_relationships where id=REL) = 'client', r);
  r := pg_temp.run_as(C, $q$update public.coaching_calls set status='cancelled' where id='c2220000-0000-0000-0000-00000000ca01' and status='scheduled'$q$);
  insert into res values ('V08 the client''s _cancelBooking still works', r = 'ok/n=1', r);
  -- V09: a booking into a FULL class is stored 'waitlisted' by 188's seat trigger (the app's upsert shape)
  insert into public.classes(id,coach_id,title,scheduled_at,max_capacity)
    values ('c2220000-0000-0000-0000-00000000ee02', K, 'LC full class', now()+interval '2 days', 0);
  r := pg_temp.run_as(C, $q$insert into public.class_bookings(class_id,user_id,status) values ('c2220000-0000-0000-0000-00000000ee02','c2220000-0000-0000-0000-0000000000b1','confirmed')$q$);
  insert into res values ('V09 a booking into a full class is stored as waitlisted (188 seat trigger)',
    r = 'ok/n=1' and (select status from public.class_bookings where class_id='c2220000-0000-0000-0000-00000000ee02') = 'waitlisted', r);
end $$;

-- K: all eleven constraints present and NOT VALID (existing rows are the owner's to validate)
insert into res
select 'K01 the eleven 243 constraints exist and are NOT VALID', count(*) = 11 and bool_and(not convalidated),
       count(*)||' found, validated='||coalesce(sum(convalidated::int),0)
  from pg_constraint where conname like '%\_check\_243' and connamespace = 'public'::regnamespace;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
