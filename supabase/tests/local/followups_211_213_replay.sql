-- Migrations 211-213 regression (core follow-ups S-02, S-03, team-membership audit).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   211  a client's booked call keeps its slot's time and length: the client cannot rewrite
--        scheduled_at / duration_minutes / availability_slot_id, and a client booking takes the
--        slot's length (S-02)
--   212  only role = 'coach' creates or changes bookable availability (S-03)
--   213  a coach_team_members status change is audited instead of failing; the
--        coach_client_relationships audit is unchanged
--
-- Every client write is issued as `authenticated` with JWT claims (RLS on), in the app's own
-- shape where the app has one (cited per row). Every refusal is checked by the table's state,
-- not only by the error, and every refusal has a positive control.
-- On 000-210 the refusal rows FAIL: that is the reproduction. On 000-213 every row PASSes.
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

-- Run `stmt` on the service path (postgres, no JWT). Same result shape; a failure is contained.
create function pg_temp.run_svc(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  begin execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  return r;
end $$;

-- Fixtures (as postgres: the service path) -----------------------------------------------------
--   K  coach                 C  K's client (coach-activated: Coach-Guided access)
--   M  member with no coach  V  vendor            K2 a second coach (team lead of K)
insert into auth.users(id,email) values
  ('f1100000-0000-0000-0000-0000000000c1','fu-coach@local'),
  ('f1100000-0000-0000-0000-0000000000c2','fu-coach2@local'),
  ('f1100000-0000-0000-0000-0000000000b1','fu-client@local'),
  ('f1100000-0000-0000-0000-0000000000a1','fu-member@local'),
  ('f1100000-0000-0000-0000-0000000000e1','fu-vendor@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach'  where id in ('f1100000-0000-0000-0000-0000000000c1','f1100000-0000-0000-0000-0000000000c2');
update public.user_profiles set role='vendor' where id = 'f1100000-0000-0000-0000-0000000000e1';
update public.user_profiles set role='client' where id in ('f1100000-0000-0000-0000-0000000000b1','f1100000-0000-0000-0000-0000000000a1');
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status) values
               ('f1100000-0000-0000-0000-0000000000c1','approved'),('f1100000-0000-0000-0000-0000000000c2','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ('f1100000-0000-0000-0000-0000000000c1','f1100000-0000-0000-0000-0000000000b1','active','coach');
insert into public.coach_availability(id,coach_id,slot_time,duration_minutes,is_booked) values
  ('f1100000-0000-0000-0000-0000000005a1','f1100000-0000-0000-0000-0000000000c1', now()+interval '2 days', 30, false),
  ('f1100000-0000-0000-0000-0000000005a2','f1100000-0000-0000-0000-0000000000c1', now()+interval '3 days', 45, false),
  ('f1100000-0000-0000-0000-0000000005a3','f1100000-0000-0000-0000-0000000000c1', now()+interval '4 days', 30, false),
  ('f1100000-0000-0000-0000-0000000005a4','f1100000-0000-0000-0000-0000000000c1', now()+interval '5 days', 60, false),
  ('f1100000-0000-0000-0000-0000000005a5','f1100000-0000-0000-0000-0000000000c1', now()+interval '8 days', 30, false),
  -- a slot a non-coach made before 212 (the service path stands in for the old policy)
  ('f1100000-0000-0000-0000-0000000005b1','f1100000-0000-0000-0000-0000000000a1', now()+interval '6 days', 30, false);

-- ============================================================================================
-- 211 · a client's booked call keeps its slot's time and length (S-02)
-- ============================================================================================
do $$
declare
  K  constant uuid := 'f1100000-0000-0000-0000-0000000000c1';
  C  constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  S1 constant uuid := 'f1100000-0000-0000-0000-0000000005a1';
  S2 constant uuid := 'f1100000-0000-0000-0000-0000000005a2';
  S3 constant uuid := 'f1100000-0000-0000-0000-0000000005a3';
  S4 constant uuid := 'f1100000-0000-0000-0000-0000000005a4';
  r text; x text; n int; cid uuid; cid2 uuid; t0 timestamptz; d0 int; st timestamptz;
begin
  -- T00 positive: the app's booking (booking_screen.dart _book: id, slot, slot_time, slot length, type, 'scheduled')
  cid := 'f1100000-0000-0000-0000-00000000ca11';
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,call_type,status) values (%L,%L,%L,%L,(select slot_time from public.coach_availability where id=%L),30,'check_in','scheduled')$q$, cid, C, K, S1, S1));
  select scheduled_at, duration_minutes into t0, d0 from public.coaching_calls where id=cid;
  select slot_time into st from public.coach_availability where id=S1;
  insert into res values ('T00 a client books a slot exactly as the app does (positive control)', r='ok/n=1' and t0=st and d0=30, r||' len='||d0);
  -- T01 the client moves its booked call to a time the coach never offered
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set scheduled_at=now()+interval '40 days' where id=%L$q$, cid));
  select scheduled_at into x from public.coaching_calls where id=cid;
  insert into res values ('T01 a client cannot rewrite its booked call''s scheduled_at (S-02)', x::timestamptz=st and r like '42501%', r||' time_is_slot='||(x::timestamptz=st));
  -- T02 the client stretches its 30-minute call to ten hours
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set duration_minutes=600 where id=%L$q$, cid));
  select duration_minutes into n from public.coaching_calls where id=cid;
  insert into res values ('T02 a client cannot rewrite its booked call''s duration_minutes (S-02)', n=30 and r like '42501%', r||' len='||n);
  -- T03 the client unhooks the call from its slot (187 then skips it) and sets any time
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set availability_slot_id=null, scheduled_at=now()+interval '41 days' where id=%L$q$, cid));
  select availability_slot_id::text into x from public.coaching_calls where id=cid;
  select count(*) into n from public.coach_availability where id=S1 and is_booked;
  insert into res values ('T03 a client cannot unhook its call from the slot and pick a time', coalesce(x=S1::text,false) and n=1 and r like '42501%', r||' slot_kept='||coalesce((x=S1::text)::text,'false')||' slot_booked='||n);
  update public.coaching_calls set availability_slot_id=S1, scheduled_at=st, duration_minutes=30 where id=cid;  -- (service path: undo T01-T03 if they landed)
  -- T04 the client moves its call onto another of the coach's free slots (no app path; cancel + book is)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set availability_slot_id=%L where id=%L$q$, S3, cid));
  select availability_slot_id::text into x from public.coaching_calls where id=cid;
  insert into res values ('T04 a client cannot move its booked call to another slot (it cancels and re-books)', x=S1::text and r like '42501%', r||' slot_kept='||(x=S1::text));
  update public.coaching_calls set availability_slot_id=S1 where id=cid;                                         -- (service path: undo T04 if it landed)
  -- T05 the client books with a length of its own choosing (187 takes the slot's time, not its length)
  cid2 := 'f1100000-0000-0000-0000-00000000ca12';
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,status) values (%L,%L,%L,%L,now()+interval '3 days',600,'scheduled')$q$, cid2, C, K, S2));
  select duration_minutes into n from public.coaching_calls where id=cid2;
  insert into res values ('T05 a client booking takes the slot''s length, not its own (S-02)', r='ok/n=1' and n=45, r||' len='||coalesce(n::text,'none'));
  -- T06 positive: the client cancels (booking_screen.dart _cancelBooking: status only, still-scheduled)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set status='cancelled' where id=%L and status='scheduled'$q$, cid2));
  select count(*) into n from public.coach_availability where id=S2 and not is_booked;
  insert into res values ('T06 a client cancels its own call and the slot reopens (positive control)', r='ok/n=1' and n=1, r||' reopened='||n);
  -- T07 positive: the coach reschedules and re-lengths a call (206: the coach's scheduled_at writes are unchanged)
  r := pg_temp.run_as(K, format($q$update public.coaching_calls set scheduled_at=now()+interval '9 days', duration_minutes=50 where id=%L$q$, cid));
  select duration_minutes into n from public.coaching_calls where id=cid;
  insert into res values ('T07 the coach can still change a call''s time and length (positive control)', r='ok/n=1' and n=50, r||' len='||n);
  -- T08 positive: the client's other columns are unchanged (notes)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set notes='bring my log' where id=%L$q$, cid));
  insert into res values ('T08 a client can still write its call''s notes (positive control)', r='ok/n=1', r);
  -- T09 positive: the coach creates a slotless call for its active client with its own time and length (195/206)
  r := pg_temp.run_as(K, format($q$insert into public.coaching_calls(coach_id,client_id,scheduled_at,duration_minutes) values (%L,%L,now()+interval '11 days',90)$q$, K, C));
  select count(*) into n from public.coaching_calls where coach_id=K and client_id=C and duration_minutes=90;
  insert into res values ('T09 a coach creates a call with its own time and length (positive control)', r='ok/n=1' and n=1, r);
  -- T10 positive: the service path may still rewrite any call (support, repairs)
  r := pg_temp.run_svc(format($q$update public.coaching_calls set duration_minutes=15, scheduled_at=now()+interval '12 days' where id=%L$q$, cid));
  insert into res values ('T10 the service path is unchanged (positive control)', r='ok/n=1', r);
  -- T11 a client cannot write a slot-booked call it re-books at another slot's length either (same slot rule, S4 is 60)
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,status) values (%L,%L,%L,now()+interval '5 days',5,'scheduled')$q$, C, K, S4));
  select duration_minutes into n from public.coaching_calls where availability_slot_id=S4 and client_id=C;
  insert into res values ('T11 a client booking a 60-minute slot gets 60 minutes, not 5', r='ok/n=1' and n=60, r||' len='||coalesce(n::text,'none'));
end $$;

-- ============================================================================================
-- 212 · only a coach offers bookable availability (S-03)
-- ============================================================================================
do $$
declare
  K  constant uuid := 'f1100000-0000-0000-0000-0000000000c1';
  K2 constant uuid := 'f1100000-0000-0000-0000-0000000000c2';
  C  constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  M  constant uuid := 'f1100000-0000-0000-0000-0000000000a1';
  V  constant uuid := 'f1100000-0000-0000-0000-0000000000e1';
  MB constant uuid := 'f1100000-0000-0000-0000-0000000005b1';
  r text; x text; n int;
  app_slot constant text := $q$insert into public.coach_availability(coach_id,slot_time,duration_minutes,type,is_booked) values (%L,now()+interval '%s days',30,'check_in',false)$q$;
begin
  -- A01 a member with no coach offers itself a bookable slot (the app's _save shape)
  r := pg_temp.run_as(M, format(app_slot, M, 20));
  select count(*) into n from public.coach_availability where coach_id=M and id<>MB;
  insert into res values ('A01 a member who is not a coach cannot create availability (S-03)', n=0 and r like '42501%', r||' slots='||n);
  -- A02 a coached client does the same
  r := pg_temp.run_as(C, format(app_slot, C, 21));
  select count(*) into n from public.coach_availability where coach_id=C;
  insert into res values ('A02 a client cannot create availability (S-03)', n=0 and r like '42501%', r||' slots='||n);
  -- A03 a vendor does the same
  r := pg_temp.run_as(V, format(app_slot, V, 22));
  select count(*) into n from public.coach_availability where coach_id=V;
  insert into res values ('A03 a vendor cannot create availability (S-03)', n=0 and r like '42501%', r||' slots='||n);
  -- A04 a non-coach re-times a slot it made before 212 (UPDATE's new row is checked too)
  r := pg_temp.run_as(M, format($q$update public.coach_availability set slot_time=now()+interval '23 days' where id=%L$q$, MB));
  select (slot_time < now()+interval '7 days')::text into x from public.coach_availability where id=MB;
  insert into res values ('A04 a non-coach cannot re-offer a slot it made earlier (S-03)', x='true' and r like '42501%', r||' unchanged='||x);
  -- A05 positive: a non-coach may still remove its own old slot (USING unchanged)
  r := pg_temp.run_as(M, format($q$delete from public.coach_availability where id=%L$q$, MB));
  select count(*) into n from public.coach_availability where id=MB;
  insert into res values ('A05 a non-coach can still delete a slot it made earlier (positive control)', r='ok/n=1' and n=0, r);
  -- A06 positive: the coach publishes a slot (coach_availability_screen.dart _save)
  r := pg_temp.run_as(K, format(app_slot, K, 24));
  insert into res values ('A06 a coach publishes a slot exactly as the app does (positive control)', r='ok/n=1', r);
  -- A07 positive: the coach reopens a slot (coach_availability_screen.dart _reopenSlot) and deletes one (_delete)
  r := pg_temp.run_as(K, $q$update public.coach_availability set is_booked=false where coach_id='f1100000-0000-0000-0000-0000000000c1' and slot_time > now()+interval '23 days'$q$);
  x := pg_temp.run_as(K, $q$delete from public.coach_availability where coach_id='f1100000-0000-0000-0000-0000000000c1' and slot_time > now()+interval '23 days'$q$);
  insert into res values ('A07 a coach reopens and deletes its own slot (positive control)', r='ok/n=1' and x='ok/n=1', r||' / '||x);
  -- A08 a coach still cannot write a slot naming another coach (unchanged)
  r := pg_temp.run_as(K, format(app_slot, K2, 25));
  select count(*) into n from public.coach_availability where coach_id=K2;
  insert into res values ('A08 a coach cannot create a slot for another coach (unchanged)', n=0 and r like '42501%', r||' slots='||n);
  -- A09 positive: a client cannot write a slot, yet booking still marks it booked (187's definer trigger)
  r := pg_temp.run_as(C, $q$insert into public.coaching_calls(client_id,coach_id,availability_slot_id,scheduled_at,status) values ('f1100000-0000-0000-0000-0000000000b1','f1100000-0000-0000-0000-0000000000c1','f1100000-0000-0000-0000-0000000005a5',now()+interval '8 days','scheduled')$q$);
  select count(*) into n from public.coach_availability where id='f1100000-0000-0000-0000-0000000005a5' and is_booked;
  insert into res values ('A09 a client booking still marks the coach''s slot booked (187 unchanged, positive control)', r='ok/n=1' and n=1, r||' booked='||n);
  -- A10 positive: every member still reads the coach's slots (booking_screen.dart _load)
  r := pg_temp.run_as(M, $q$select 1 from public.coach_availability where coach_id='f1100000-0000-0000-0000-0000000000c1'$q$);
  insert into res values ('A10 members still read a coach''s availability (positive control)', r like 'ok/n=%' and r<>'ok/n=0', r);
end $$;

-- ============================================================================================
-- 213 · a team-membership status change is audited, not refused
-- ============================================================================================
do $$
declare
  K  constant uuid := 'f1100000-0000-0000-0000-0000000000c1';
  K2 constant uuid := 'f1100000-0000-0000-0000-0000000000c2';
  C  constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  M  constant uuid := 'f1100000-0000-0000-0000-0000000000a1';
  r text; x text; n int; tm uuid; rel uuid; ps uuid; before_n int;
begin
  -- K2 leads a team; K is invited onto it (the member-originated insert, 133)
  tm := 'f1100000-0000-0000-0000-0000000007e1';
  insert into public.coach_team_members(id,coach_id,member_id,status) values (tm, K2, K, 'invited');
  select count(*) into before_n from public.audit_events where action='coach_team_members.status';
  -- R01 the invited -> active transition (the governed conversion's write; the service path is its only writer)
  r := pg_temp.run_svc(format($q$update public.coach_team_members set status='active' where id=%L$q$, tm));
  select status into x from public.coach_team_members where id=tm;
  insert into res values ('R01 a team membership''s status can change (151 errored: record "new" has no field "client_id")', r='ok/n=1' and x='active', r||' now='||x);
  -- R02 ... and it is audited exactly as 151 intended: action, category, subject = the lead (coach_id), status delta
  ps := public.audit_mint_pseudonym(K2);
  select count(*) into n from public.audit_events
   where action='coach_team_members.status' and category='relationship_change' and outcome='success'
     and subject_pseudonym=ps
     and delta = jsonb_build_object('before',jsonb_build_object('status','invited'),'after',jsonb_build_object('status','active'));
  insert into res values ('R02 the team-membership status change is audited once (subject = lead, status before/after)', n=1, 'events='||n||' new_rows='||((select count(*) from public.audit_events where action='coach_team_members.status')-before_n));
  -- R03 a non-status change of a team membership emits nothing and succeeds
  select count(*) into before_n from public.audit_events where action='coach_team_members.status';
  r := pg_temp.run_svc(format($q$update public.coach_team_members set role='nutrition_coach' where id=%L$q$, tm));
  select count(*) - before_n into n from public.audit_events where action='coach_team_members.status';
  insert into res values ('R03 a non-status team-membership change emits no audit row (positive control)', r='ok/n=1' and n=0, r||' new_rows='||n);
  -- R04 the coach_client_relationships audit is unchanged: subject = the client, status delta
  select id into rel from public.coach_client_relationships where coach_id=K and client_id=C;
  select count(*) into before_n from public.audit_events where action='coach_client_relationships.status';
  r := pg_temp.run_svc(format($q$update public.coach_client_relationships set status='ended' where id=%L$q$, rel));
  select status into x from public.coach_client_relationships where id=rel;
  ps := public.audit_mint_pseudonym(C);
  select count(*) into n from public.audit_events
   where action='coach_client_relationships.status' and category='relationship_change' and outcome='success'
     and subject_pseudonym=ps
     and delta = jsonb_build_object('before',jsonb_build_object('status','active'),'after',jsonb_build_object('status',x));
  insert into res values ('R04 a coach-client relationship status change is audited as before (positive control)',
    r='ok/n=1' and x<>'active' and n=1, r||' now='||x||' events='||n);
  -- R05 a non-status relationship change emits nothing (positive control)
  select count(*) into before_n from public.audit_events where action='coach_client_relationships.status';
  r := pg_temp.run_svc(format($q$update public.coach_client_relationships set specialty='strength' where id=%L$q$, rel));
  select count(*) - before_n into n from public.audit_events where action='coach_client_relationships.status';
  insert into res values ('R05 a non-status relationship change emits no audit row (positive control)', r='ok/n=1' and n=0, r||' new_rows='||n);
  -- R06 a team membership is revoked (active -> revoked, 132's lifecycle): audited too
  r := pg_temp.run_svc(format($q$update public.coach_team_members set status='revoked' where id=%L$q$, tm));
  select count(*) into n from public.audit_events
   where action='coach_team_members.status' and delta->'before'->>'status'='active';
  insert into res values ('R06 ending a team membership is audited (151 errored)', r='ok/n=1' and n=1, r||' events='||n);
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
