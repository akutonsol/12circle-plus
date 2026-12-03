-- Migrations 205-207 regression: the evidence that scoring rests on cannot be forged by the member
-- it scores. LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   205  event check-in (checked_in_at / status 'attended') is the event host's write (F06)
--   206  a coaching call has two different parties, a client books it as the app does, and the
--        client cannot attest it took place or re-target it (F07)
--   207  a workout session's lifecycle is the server's: a client cannot INSERT a completed
--        session, cannot rename the workout a session is for, and completed_at / the measured
--        duration are stamped by the server at the one completion transition (E3, decision-free part)
--
-- Every client write is issued as `authenticated` with JWT claims (RLS on), in the app's own
-- shape where the app has one (cited per row). Every refusal is checked by the table's state,
-- not only by the error, and every refusal has a positive control.
-- On 000-204 the refusal rows FAIL: that is the reproduction. On 000-207 every row PASSes.
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

-- Run `stmt` as `u` (role authenticated, RLS on). Returns 'ok/n=<rows>' or '<SQLSTATE>:<message>'.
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

-- The loopback shim does not grant pgcrypto's gen_random_bytes to `authenticated`; hosted
-- Supabase does, and event_registrations.qr_code's DEFAULT calls it. Rolled back with the rest.
do $g$ begin execute 'grant execute on function gen_random_bytes(integer) to authenticated'; exception when others then null; end $g$;

-- Fixtures (as postgres: the service path) -----------------------------------------------------
--   M  member with no coach            V  vendor hosting event EV        V2 another vendor
--   K  coach                           C  K's client (coach-activated: Coach-Guided access)
--   EV V's event, EV2 V2's event
insert into auth.users(id,email) values
  ('e5c00000-0000-0000-0000-0000000000a1','se-member@local'),
  ('e5c00000-0000-0000-0000-0000000000e1','se-vendor@local'),
  ('e5c00000-0000-0000-0000-0000000000e2','se-vendor2@local'),
  ('e5c00000-0000-0000-0000-0000000000c1','se-coach@local'),
  ('e5c00000-0000-0000-0000-0000000000b1','se-client@local')
on conflict (id) do nothing;
update public.user_profiles set role='vendor' where id in ('e5c00000-0000-0000-0000-0000000000e1','e5c00000-0000-0000-0000-0000000000e2');
update public.user_profiles set role='coach'  where id = 'e5c00000-0000-0000-0000-0000000000c1';
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status) values ('e5c00000-0000-0000-0000-0000000000c1','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ('e5c00000-0000-0000-0000-0000000000c1','e5c00000-0000-0000-0000-0000000000b1','active','coach');
insert into public.events(id,title,event_date,vendor_id,status) values
  ('e5c00000-0000-0000-0000-00000000ee01','Run club',now()+interval '7 days','e5c00000-0000-0000-0000-0000000000e1','published'),
  ('e5c00000-0000-0000-0000-00000000ee02','Yoga',now()+interval '8 days','e5c00000-0000-0000-0000-0000000000e2','published');
insert into public.coach_availability(id,coach_id,slot_time,is_booked) values
  ('e5c00000-0000-0000-0000-0000000005a1','e5c00000-0000-0000-0000-0000000000c1', now()+interval '2 days', false),
  ('e5c00000-0000-0000-0000-0000000005a2','e5c00000-0000-0000-0000-0000000000c1', now()+interval '3 days', false),
  ('e5c00000-0000-0000-0000-0000000005a3','e5c00000-0000-0000-0000-0000000000c1', now()+interval '4 days', false),
  ('e5c00000-0000-0000-0000-0000000005a4','e5c00000-0000-0000-0000-0000000000c1', now()+interval '6 days', false),
  ('e5c00000-0000-0000-0000-0000000005a5','e5c00000-0000-0000-0000-0000000000c1', now()+interval '7 days', false);

-- ============================================================================================
-- 205 · event check-in is the host's
-- ============================================================================================
do $$
declare
  M  constant uuid := 'e5c00000-0000-0000-0000-0000000000a1';
  V  constant uuid := 'e5c00000-0000-0000-0000-0000000000e1';
  V2 constant uuid := 'e5c00000-0000-0000-0000-0000000000e2';
  C  constant uuid := 'e5c00000-0000-0000-0000-0000000000b1';
  EV constant uuid := 'e5c00000-0000-0000-0000-00000000ee01';
  EV2 constant uuid := 'e5c00000-0000-0000-0000-00000000ee02';
  r text; x text; n int;
begin
  -- E01 checked_in_at at INSERT (P4 F06: the field E3 proposed as attendance evidence)
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,status,checked_in_at) values (%L,%L,'attended',now())$q$, EV, M));
  select count(*) into n from public.event_registrations where user_id=M and event_id=EV and (checked_in_at is not null or status='attended');
  insert into res values ('E01 a member cannot INSERT its own registration already checked in (F06)', n=0 and r like '42501%', r||' checked_in_rows='||n);
  -- E02 status 'attended' alone at INSERT (each INSERT row starts from no registration)
  delete from public.event_registrations where user_id=M and event_id=EV;
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,status) values (%L,%L,'attended')$q$, EV, M));
  select count(*) into n from public.event_registrations where user_id=M and event_id=EV and status='attended';
  insert into res values ('E02 a member cannot INSERT status attended (no checked_in_at)', n=0 and r like '42501%', r||' attended_rows='||n);
  delete from public.event_registrations where user_id=M and event_id=EV;
  -- E03 positive: the app's own registration (event_ticket_screen.dart _register: status 'confirmed')
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-SE','confirmed')$q$, EV, M));
  select count(*) into n from public.event_registrations where user_id=M and event_id=EV and status='confirmed' and checked_in_at is null;
  insert into res values ('E03 a member registers exactly as the app does (positive control)', r='ok/n=1' and n=1, r);
  -- E04 the member UPDATEs its own registration to checked in (users manage own registrations FOR ALL)
  r := pg_temp.run_as(M, format($q$update public.event_registrations set checked_in_at=now(), status='attended' where user_id=%L and event_id=%L$q$, M, EV));
  select coalesce(checked_in_at::text,'NULL')||'/'||status into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E04 a member cannot UPDATE its own registration to checked in', x='NULL/confirmed' and r like '42501%', r||' now='||x);
  -- E05 status alone
  r := pg_temp.run_as(M, format($q$update public.event_registrations set status='attended' where user_id=%L and event_id=%L$q$, M, EV));
  select coalesce(checked_in_at::text,'NULL')||'/'||status into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E05 a member cannot UPDATE its status to attended', x='NULL/confirmed' and r like '42501%', r||' now='||x);
  -- E06 positive: the member's other own-row writes still work (status is not attendance)
  r := pg_temp.run_as(M, format($q$update public.event_registrations set status='cancelled' where user_id=%L and event_id=%L$q$, M, EV));
  select status into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E06 a member can still change a non-attendance status of its own registration (positive control)', r='ok/n=1' and x='cancelled', r||' now='||x);
  update public.event_registrations set status='confirmed' where user_id=M and event_id=EV;
  -- E07 positive: the host checks the member in, with the app's exact payload (vendor_service.dart setCheckedIn)
  r := pg_temp.run_as(V, format($q$update public.event_registrations set checked_in_at=now(), status='attended' where user_id=%L and event_id=%L$q$, M, EV));
  select (checked_in_at is not null)::text||'/'||status into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E07 the event host checks a member in (vendor_service.setCheckedIn, positive control)', r='ok/n=1' and x='true/attended', r||' now='||x);
  -- E08 the member cannot undo or move the host's check-in
  r := pg_temp.run_as(M, format($q$update public.event_registrations set checked_in_at=now()-interval '3 days' where user_id=%L and event_id=%L$q$, M, EV));
  x := pg_temp.run_as(M, format($q$update public.event_registrations set checked_in_at=null, status='registered' where user_id=%L and event_id=%L$q$, M, EV));
  select coalesce((checked_in_at = now())::text,'NULL')||'/'||status into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E08 a member cannot rewrite or remove the host''s check-in', x='true/attended' and r like '42501%', r||' now='||x);
  -- E09 positive: the host un-checks (setCheckedIn(false): status 'registered', checked_in_at null)
  r := pg_temp.run_as(V, format($q$update public.event_registrations set checked_in_at=null, status='registered' where user_id=%L and event_id=%L$q$, M, EV));
  select coalesce(checked_in_at::text,'NULL')||'/'||status into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E09 the host can undo a check-in (setCheckedIn(false), positive control)', r='ok/n=1' and x='NULL/registered', r||' now='||x);
  -- E10 another vendor cannot check in at an event it does not host (RLS; unchanged guard)
  r := pg_temp.run_as(V2, format($q$update public.event_registrations set checked_in_at=now(), status='attended' where user_id=%L and event_id=%L$q$, M, EV));
  select coalesce(checked_in_at::text,'NULL') into x from public.event_registrations where user_id=M and event_id=EV;
  insert into res values ('E10 a vendor who does not host the event cannot check anyone in (unchanged guard)', x='NULL', r||' checked_in_at='||x);
  -- E11 the host cannot check ITSELF in at its own event (host registers, then self-check-in)
  r := pg_temp.run_as(V, format($q$insert into public.event_registrations(event_id,user_id,status) values (%L,%L,'confirmed')$q$, EV, V));
  x := pg_temp.run_as(V, format($q$update public.event_registrations set checked_in_at=now(), status='attended' where user_id=%L and event_id=%L$q$, V, EV));
  select coalesce(checked_in_at::text,'NULL')||'/'||status into r from public.event_registrations where user_id=V and event_id=EV;
  insert into res values ('E11 an event host cannot check itself in', r='NULL/confirmed' and x like '42501%', x||' now='||r);
  -- E12 positive: the service path (stripe-webhook upsert, uid NULL) is unchanged, and the server may record attendance
  insert into public.event_registrations(event_id,user_id,status,paid) values (EV2, C, 'registered', true)
    on conflict (event_id,user_id) do update set status=excluded.status, paid=excluded.paid;
  update public.event_registrations set checked_in_at=now(), status='attended' where event_id=EV2 and user_id=C;
  select (paid)::text||'/'||status into x from public.event_registrations where event_id=EV2 and user_id=C;
  insert into res values ('E12 the service path (webhook grant, server check-in) is unchanged (positive control)', x='true/attended', x);
end $$;

-- ============================================================================================
-- 206 · coaching calls: two parties, booked as the app books, attested by the coach
-- ============================================================================================
do $$
declare
  M  constant uuid := 'e5c00000-0000-0000-0000-0000000000a1';
  K  constant uuid := 'e5c00000-0000-0000-0000-0000000000c1';
  C  constant uuid := 'e5c00000-0000-0000-0000-0000000000b1';
  S1 constant uuid := 'e5c00000-0000-0000-0000-0000000005a1';
  S2 constant uuid := 'e5c00000-0000-0000-0000-0000000005a2';
  S3 constant uuid := 'e5c00000-0000-0000-0000-0000000005a3';
  r text; x text; n int; cid uuid;
begin
  -- C01 P4 F07: a member with no coach inserts calls with ITSELF as the coach, already 'completed'
  r := pg_temp.run_as(M, format($q$insert into public.coaching_calls(client_id,coach_id,scheduled_at,status) values (%L,%L,now()-interval '1 day','completed')$q$, M, M));
  select count(*) into n from public.coaching_calls where client_id=M;
  insert into res values ('C01 a member cannot insert a call with itself as the coach (F07)', n=0 and r like '42501%', r||' calls='||n);
  -- C02 the same, 'scheduled' (a self-call is never a call, whatever its status)
  r := pg_temp.run_as(K, format($q$insert into public.coaching_calls(client_id,coach_id,scheduled_at,status) values (%L,%L,now()+interval '1 day','scheduled')$q$, K, K));
  select count(*) into n from public.coaching_calls where client_id=K;
  insert into res values ('C02 a coach cannot insert a call with itself as the client', n=0 and r like '42501%', r||' calls='||n);
  -- C03 a client WITH Coach-Guided access inserts a call already 'completed'
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values (%L,%L,%L,now(),'completed')$q$, C, K, S3));
  select count(*) into n from public.coaching_calls where client_id=C and status='completed';
  insert into res values ('C03 a client cannot insert a call that already took place', n=0 and r like '42501%', r||' completed_calls='||n);
  -- C04 a client inserts a call with no slot (the app always books one of the coach's slots)
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(client_id,coach_id,scheduled_at,status) values (%L,%L,now()+interval '9 days','scheduled')$q$, C, K));
  select count(*) into n from public.coaching_calls where client_id=C and availability_slot_id is null;
  insert into res values ('C04 a client cannot insert a call outside the coach''s offered slots', n=0 and r like '42501%', r||' slotless='||n);
  -- C05 positive: the app's booking (booking_screen.dart _book: slot, its time, 'scheduled')
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,call_type,status) values (%L,%L,%L,now()+interval '2 days',30,'check_in','scheduled')$q$, C, K, S1));
  select id into cid from public.coaching_calls where client_id=C and availability_slot_id=S1;
  insert into res values ('C05 a client books a slot exactly as the app does (positive control)', r='ok/n=1' and cid is not null, r);
  -- C06 the client marks its own call completed (attests attendance)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set status='completed' where id=%L$q$, cid));
  select status into x from public.coaching_calls where id=cid;
  insert into res values ('C06 a client cannot mark its own call completed', x='scheduled' and r like '42501%', r||' now='||x);
  -- C07 the client re-targets its call at itself / another coach
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set coach_id=%L, availability_slot_id=null where id=%L$q$, C, cid));
  x := pg_temp.run_as(C, format($q$update public.coaching_calls set coach_id=%L, availability_slot_id=null where id=%L$q$, M, cid));
  select (coach_id = K)::text into r from public.coaching_calls where id=cid;
  insert into res values ('C07 a client cannot move its call to itself or to another person', r='true' and x like '42501%',
    'coach_unchanged='||r||' to_other='||x);
  update public.coaching_calls set coach_id=K, availability_slot_id=S1 where id=cid;  -- (service path: undo C07 if it landed)
  -- C08 the coach moves the call to another client
  r := pg_temp.run_as(K, format($q$update public.coaching_calls set client_id=%L where id=%L$q$, M, cid));
  select (client_id = C)::text into x from public.coaching_calls where id=cid;
  insert into res values ('C08 a coach cannot move a call to another client', x='true' and r like '42501%', r||' client_unchanged='||x);
  update public.coaching_calls set client_id=C where id=cid;  -- (service path: undo C08 if it landed)
  -- C09 positive: the coach marks the call completed (the other party attests it)
  r := pg_temp.run_as(K, format($q$update public.coaching_calls set status='completed' where id=%L$q$, cid));
  select status into x from public.coaching_calls where id=cid;
  insert into res values ('C09 the coach can mark a client''s call completed (positive control)', r='ok/n=1' and x='completed', r||' now='||x);
  -- C10 positive: the client cancels (booking_screen.dart _cancelBooking) and the coach cancels (coach_availability_screen)
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values (%L,%L,%L,now()+interval '3 days','scheduled')$q$, C, K, S2));
  x := pg_temp.run_as(C, format($q$update public.coaching_calls set status='cancelled' where client_id=%L and availability_slot_id=%L and status='scheduled'$q$, C, S2));
  insert into res values ('C10 a client books and cancels its own call (positive control)', r='ok/n=1' and x='ok/n=1', r||' / '||x);
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values (%L,%L,%L,now()+interval '3 days','scheduled')$q$, C, K, S2));
  x := pg_temp.run_as(K, format($q$update public.coaching_calls set status='cancelled' where coach_id=%L and availability_slot_id=%L and status='scheduled'$q$, K, S2));
  insert into res values ('C11 a client re-books a freed slot and the coach cancels it (positive control)', r='ok/n=1' and x='ok/n=1', r||' / '||x);
  -- C12 a client cannot re-open a cancelled call
  select id into cid from public.coaching_calls where client_id=C and availability_slot_id=S2 and status='cancelled' limit 1;
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set status='scheduled' where id=%L$q$, cid));
  select status into x from public.coaching_calls where id=cid;
  insert into res values ('C12 a client cannot re-open a cancelled call (only cancelling is the client''s)', x='cancelled' and r like '42501%', r||' now='||x);
  -- C13 positive: a coach creates a call for its active client (195: "calls the coach creates are unaffected")
  r := pg_temp.run_as(K, format($q$insert into public.coaching_calls(coach_id,client_id,scheduled_at) values (%L,%L,now()+interval '5 days')$q$, K, C));
  insert into res values ('C13 a coach creates a call for its active client (positive control)', r='ok/n=1', r);
  -- C14 a member without access to the coach still cannot book (195, unchanged guard)
  r := pg_temp.run_as(M, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values (%L,%L,%L,now()+interval '6 days','scheduled')$q$, M, K, 'e5c00000-0000-0000-0000-0000000005a4'));
  insert into res values ('C14 a member with no Coach-Guided access cannot book (195, unchanged guard)', r like '42501%', r);
  -- C16 a member with no coach offers ITSELF a slot ("Coaches manage own availability" has no role
  --     check) and books it as its own client: slot, 'scheduled' -- the app's exact booking shape
  r := pg_temp.run_as(M, format($q$insert into public.coach_availability(id,coach_id,slot_time) values ('e5c00000-0000-0000-0000-0000000005b1',%L,now()+interval '1 day')$q$, M));
  x := pg_temp.run_as(M, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values (%L,%L,'e5c00000-0000-0000-0000-0000000005b1',now()+interval '1 day','scheduled')$q$, M, M));
  select count(*) into n from public.coaching_calls where client_id=M and coach_id=M and availability_slot_id='e5c00000-0000-0000-0000-0000000005b1';
  insert into res values ('C16 a member cannot book its own self-made slot as its own client', n=0 and x like '42501%', 'slot:'||r||' book:'||x||' self_calls='||n);
  -- C17 a coach books one of its own slots as its own client
  x := pg_temp.run_as(K, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values (%L,%L,%L,now()+interval '7 days','scheduled')$q$, K, K, 'e5c00000-0000-0000-0000-0000000005a5'));
  select count(*) into n from public.coaching_calls where client_id=K and coach_id=K and availability_slot_id='e5c00000-0000-0000-0000-0000000005a5';
  insert into res values ('C17 a coach cannot book its own slot as its own client', n=0 and x like '42501%', x||' self_calls='||n);
  -- C15 positive: the service path may still write any call shape
  insert into public.coaching_calls(client_id,coach_id,scheduled_at,status) values (C, K, now()-interval '2 days', 'completed');
  insert into res values ('C15 the service path is unchanged (positive control)', true, 'inserted');
end $$;

-- ============================================================================================
-- 207 · the workout session lifecycle is the server's
-- ============================================================================================
do $$
declare
  M  constant uuid := 'e5c00000-0000-0000-0000-0000000000a1';
  C  constant uuid := 'e5c00000-0000-0000-0000-0000000000b1';
  r text; x text; n int; sid uuid; sid2 uuid;
begin
  -- W01 P4 F01: a session INSERTed already completed (no sets, no time) -- the farm's whole step
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(user_id,workout_id,workout_title,status,completed_at,duration_seconds)
                                    values (%L,'farm-1','Farm','completed',now(),3600)$q$, M));
  select count(*) into n from public.workout_sessions where user_id=M and status='completed';
  insert into res values ('W01 a member cannot INSERT a session that is already completed (F01)', n=0 and r like '42501%', r||' completed='||n);
  -- W02 positive: the app's createSession (workout_session_store.dart: in_progress, no started_at)
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(user_id,workout_id,workout_title,workout_snapshot,status,elapsed_seconds)
                                    values (%L,'wk-legs','Legs','{}'::jsonb,'in_progress',0)$q$, M));
  select id into sid from public.workout_sessions where user_id=M and workout_id='wk-legs';
  insert into res values ('W02 a member starts a session exactly as the app does (positive control)', r='ok/n=1' and sid is not null, r);
  -- W03 a client-sent started_at / completed_at at INSERT is not the record (108: the database stamps the start)
  delete from public.workout_sessions where id=sid;
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(user_id,workout_id,workout_title,status,started_at,completed_at)
                                    values (%L,'wk-legs','Legs','in_progress',now()-interval '5 hours',now())$q$, M));
  select id, (started_at = now())::text||'/'||coalesce(completed_at::text,'NULL') into sid, x from public.workout_sessions where user_id=M and workout_id='wk-legs';
  insert into res values ('W03 started_at is the server''s and an open session has no completed_at, whatever the client sends', r='ok/n=1' and x='true/NULL', r||' started_now/completed='||x);
  -- W04 the member renames the workout of its session (a fresh workout_id per rename was a fresh workout_start / workout_complete award key)
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set workout_id='farm-2' where id=%L$q$, sid));
  select workout_id into x from public.workout_sessions where id=sid;
  insert into res values ('W04 a member cannot rename the workout an open session is for', x='wk-legs' and r like '42501%', r||' now='||x);
  -- W05 positive: the app's in-progress writes still land (saveElapsed, saveCursor, acknowledgeWarmup, saveSnapshot)
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set elapsed_seconds=120, current_exercise_id='e1', current_set_id='e1:s1',
                                    warmup_acknowledged_at=now(), workout_snapshot='{"swapped":true}'::jsonb where id=%L$q$, sid));
  insert into res values ('W05 the app''s in-progress session writes still land (positive control)', r='ok/n=1', r);
  -- W06 the completion: the app's completeSession payload with a forged completed_at and an impossible duration
  update public.workout_sessions set started_at = now() - interval '30 minutes' where id=sid;   -- (service path: the session began 30 min ago)
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed', completed_at=now()-interval '10 days',
                                    duration_seconds=7200, idle_seconds=10, calories_burned=300 where id=%L$q$, sid));
  select (completed_at = now())::text||'/'||duration_seconds||'/'||status into x from public.workout_sessions where id=sid;
  insert into res values ('W06 completion is stamped by the server: completed_at is now(), duration cannot exceed the time since the start',
    r='ok/n=1' and x='true/1800/completed', r||' completed_now/duration/status='||x);
  -- W07 positive: a plausible duration is kept as sent
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(user_id,workout_id,workout_title,status) values (%L,'wk-arms','Arms','in_progress')$q$, M));
  select id into sid2 from public.workout_sessions where user_id=M and workout_id='wk-arms';
  update public.workout_sessions set started_at = now() - interval '30 minutes' where id=sid2;
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed', completed_at=now(), duration_seconds=1500 where id=%L$q$, sid2));
  select duration_seconds into n from public.workout_sessions where id=sid2;
  insert into res values ('W07 a duration within the time since the start is kept as the app sent it (positive control)', r='ok/n=1' and n=1500, r||' duration='||n);
  -- W08 after completion: completed_at and duration are frozen; a retry of completeSession is harmless
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed', completed_at=now()+interval '2 days', duration_seconds=99999 where id=%L$q$, sid));
  select (completed_at = now())::text||'/'||duration_seconds into x from public.workout_sessions where id=sid;
  insert into res values ('W08 a completed session''s completed_at and duration cannot be rewritten (a retried completion is a no-op)', r='ok/n=1' and x='true/1800', r||' now='||x);
  -- W09 the completed session cannot be renamed either (one completed session = one workout_complete key)
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set workout_id='farm-3' where id=%L$q$, sid));
  select workout_id into x from public.workout_sessions where id=sid;
  insert into res values ('W09 a member cannot rename a completed session''s workout', x='wk-legs' and r like '42501%', r||' now='||x);
  -- W10 abandon: no completed_at, whatever the client sends; terminal (unchanged)
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(user_id,workout_id,workout_title,status) values (%L,'wk-back','Back','in_progress')$q$, M));
  select id into sid2 from public.workout_sessions where user_id=M and workout_id='wk-back';
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set status='abandoned', completed_at=now() where id=%L$q$, sid2));
  x := pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed' where id=%L$q$, sid2));
  select status||'/'||coalesce(completed_at::text,'NULL') into r from public.workout_sessions where id=sid2;
  insert into res values ('W10 an abandoned session has no completed_at and cannot then be completed', r='abandoned/NULL' and x not like 'ok%', r||' complete_after='||x);
  -- W11 positive: the I-WRK-01 live fixture's shape (an 'abandoned' session INSERTed by the fixture identity)
  r := pg_temp.run_as(C, format($q$insert into public.workout_sessions(user_id,workout_title,status) values (%L,'WRK01-PROBE-local','abandoned')$q$, C));
  insert into res values ('W11 a member may still INSERT an abandoned session (the WRK01 live fixture, positive control)', r='ok/n=1', r);
  -- W12 the member cannot move started_at afterwards (a back-dated start would widen the duration bound)
  r := pg_temp.run_as(C, format($q$insert into public.workout_sessions(user_id,workout_id,workout_title,status) values (%L,'wk-c','C','in_progress')$q$, C));
  select id into sid2 from public.workout_sessions where user_id=C and workout_id='wk-c';
  r := pg_temp.run_as(C, format($q$update public.workout_sessions set started_at=now()-interval '9 hours' where id=%L$q$, sid2));
  select (started_at = now())::text into x from public.workout_sessions where id=sid2;
  insert into res values ('W12 a member cannot move a session''s start', x='true', r||' start_is_server_now='||x);
  -- W13 the completion notification still fires exactly once (the AFTER UPDATE trigger, unchanged)
  select count(*) into n from public.notifications where recipient_id=M and data->>'session_id' = sid::text;
  insert into res values ('W13 completing still notifies the member once (unchanged trigger, positive control)', n=1, 'notifications='||n);
  -- W14 the service path may still write a completed session (imports, repairs)
  insert into public.workout_sessions(user_id,workout_id,workout_title,status,completed_at) values (C,'svc','Svc','completed',now()-interval '1 day');
  select count(*) into n from public.workout_sessions where user_id=C and workout_id='svc' and completed_at < now();
  insert into res values ('W14 the service path is unchanged (positive control)', n=1, 'rows='||n);
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
