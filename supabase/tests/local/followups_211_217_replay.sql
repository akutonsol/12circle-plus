-- Migrations 211-217 regression (core follow-ups S-02, S-03, team-membership audit; payment
-- review 2 R2-F1; scoring review 3 R3-D2/D3/D4/D8/D12).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   211  a client's booked call keeps its slot's time, length and type: the client cannot rewrite
--        scheduled_at / duration_minutes / call_type / availability_slot_id (incl. -> NULL), a
--        client booking takes the slot's length (S-02, R3-D2), and a client cancels only a call
--        that is still scheduled (R3-D3)
--   212  only role = 'coach' creates or changes bookable availability (S-03)
--   213  a coach_team_members status change is audited instead of failing; the
--        coach_client_relationships audit is unchanged
--   214  a member cannot register itself for a paid event (R2-F1)
--   215  a workout session cannot reach 'completed' through a NULL status (R3-D4)
--   216  a penalty is taken from this month's score, not last month's (R3-D8)
--   217  a client's own action item is created_by 'client' and names only its own coach (R3-D12)
--
-- Every client write is issued as `authenticated` with JWT claims (RLS on), in the app's own
-- shape where the app has one (cited per row). Every refusal is checked by the table's state,
-- not only by the error, and every refusal has a positive control.
-- On 000-210 the refusal rows FAIL: that is the reproduction. On 000-217 every row PASSes.
-- Phase 5 hardening rows (T14-T16, E04, W20, AI06-AI10) FAIL on the pre-hardening candidate c2bf035
-- (T14, T15, E04, AI06, AI07, AI09); W20 kills mutant M09; AI10 is an observation (owner gate R3-D12).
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
insert into public.events(id,title,event_date,vendor_id,status,is_free,price) values
  ('f1100000-0000-0000-0000-00000000ee01','Paid workshop',now()+interval '9 days','f1100000-0000-0000-0000-0000000000e1','published',false,25),
  ('f1100000-0000-0000-0000-00000000ee02','Free run club',now()+interval '9 days','f1100000-0000-0000-0000-0000000000e1','published',true,0);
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
  insert into res values ('T03 a client cannot unhook its call from the slot (-> NULL) and pick a time (R3-D2)', coalesce(x=S1::text,false) and n=1 and r like '42501%', r||' slot_kept='||coalesce((x=S1::text)::text,'false')||' slot_booked='||n);
  update public.coaching_calls set availability_slot_id=S1, scheduled_at=st, duration_minutes=30 where id=cid;  -- (service path: undo T01-T03 if they landed)
  -- T04 the client moves its call onto another of the coach's free slots (no app path; cancel + book is)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set availability_slot_id=%L where id=%L$q$, S3, cid));
  select availability_slot_id::text into x from public.coaching_calls where id=cid;
  insert into res values ('T04 a client cannot move its booked call to another slot (R3-D2: it cancels and re-books)', x=S1::text and r like '42501%', r||' slot_kept='||(x=S1::text));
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
  -- T12 the client re-types its call (R3-D2: call_type is the slot's too)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set call_type='strategy' where id=%L$q$, cid));
  select call_type into x from public.coaching_calls where id=cid;
  insert into res values ('T12 a client cannot change its booked call''s call_type (R3-D2)', x='check_in' and r like '42501%', r||' type='||x);
  update public.coaching_calls set call_type='check_in' where id=cid;  -- (service path: undo T12 if it landed)
  -- T13 the coach marks the call completed; the client then "cancels" it (R3-D3): 187 would reopen the slot
  r := pg_temp.run_as(K, format($q$update public.coaching_calls set status='completed' where id=%L$q$, cid));
  x := pg_temp.run_as(C, format($q$update public.coaching_calls set status='cancelled' where id=%L$q$, cid));
  select count(*) into n from public.coaching_calls c join public.coach_availability s on s.id=c.availability_slot_id
   where c.id=cid and c.status='completed' and s.is_booked;
  insert into res values ('T13 a client cannot cancel a call its coach marked completed (R3-D3)', r='ok/n=1' and x like '42501%' and n=1, 'coach:'||r||' client:'||x||' completed_and_slot_held='||n);
end $$;

-- 211 (Phase 5 hardening, review R1-6 / R1-7): the meeting link is the coach's, and a client's
-- booking takes the slot's call type as it takes its time and length.
do $$
declare
  K  constant uuid := 'f1100000-0000-0000-0000-0000000000c1';
  C  constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  S7 constant uuid := 'f1100000-0000-0000-0000-0000000005a7';
  S8 constant uuid := 'f1100000-0000-0000-0000-0000000005a8';
  r text; x text; cid uuid := 'f1100000-0000-0000-0000-00000000ca17'; cid2 uuid := 'f1100000-0000-0000-0000-00000000ca18';
begin
  insert into public.coach_availability(id,coach_id,slot_time,duration_minutes,type,is_booked) values
    (S7, K, now()+interval '13 days', 30, 'check_in', false),
    (S8, K, now()+interval '14 days', 30, 'check_in', false);
  -- T15 the client books a check-in slot as a 90-minute strategy call (no app path: _book sends slot.type)
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,call_type,status) values (%L,%L,%L,%L,now(),30,'strategy_90','scheduled')$q$, cid2, C, K, S8));
  select call_type into x from public.coaching_calls where id=cid2;
  insert into res values ('T15 a client booking takes the slot''s call_type, not its own (R1-7)', r='ok/n=1' and x='check_in', r||' type='||coalesce(x,'none'));
  -- T16 positive: the coach sets the call's meeting link (206 kept the coach's writes)
  r := pg_temp.run_as(C, format($q$insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,call_type,status) values (%L,%L,%L,%L,(select slot_time from public.coach_availability where id=%L),30,'check_in','scheduled')$q$, cid, C, K, S7, S7));
  x := pg_temp.run_as(K, format($q$update public.coaching_calls set meeting_link='https://meet.example/coach-room' where id=%L$q$, cid));
  insert into res values ('T16 the coach sets a call''s meeting link (positive control)', r='ok/n=1' and x='ok/n=1', r||' / '||x);
  -- T14 the client replaces the coach's link with its own (phishing the coach once JOIN opens it)
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set meeting_link='https://evil.example/join' where id=%L$q$, cid));
  select meeting_link into x from public.coaching_calls where id=cid;
  insert into res values ('T14 a client cannot rewrite its call''s meeting_link (R1-6)', x='https://meet.example/coach-room' and r like '42501%', r||' link='||coalesce(x,'none'));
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
  -- 'cancelled', not the former probe value 'ended': no code path writes 'ended', and migration 243
  -- (R3-11) constrains the column to the values the code writes. The row still ends C's
  -- relationship with K exactly as before (AI01 below depends on that).
  r := pg_temp.run_svc(format($q$update public.coach_client_relationships set status='cancelled' where id=%L$q$, rel));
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

-- The loopback shim does not grant pgcrypto's gen_random_bytes to `authenticated`; hosted
-- Supabase does, and event_registrations.qr_code's DEFAULT calls it. Rolled back with the rest.
do $g$ begin execute 'grant execute on function gen_random_bytes(integer) to authenticated'; exception when others then null; end $g$;

-- ============================================================================================
-- 214 · a paid event is registered through checkout, not directly (R2-F1)
-- ============================================================================================
do $$
declare
  C   constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  M   constant uuid := 'f1100000-0000-0000-0000-0000000000a1';
  PEV constant uuid := 'f1100000-0000-0000-0000-00000000ee01';
  FEV constant uuid := 'f1100000-0000-0000-0000-00000000ee02';
  r text; n int; pay uuid;
begin
  -- E01 a member inserts its own registration for the PAID event (the app's free-event shape)
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-X','confirmed')$q$, PEV, M));
  select count(*) into n from public.event_registrations where event_id=PEV and user_id=M;
  insert into res values ('E01 a member cannot register itself for a paid event (R2-F1)', n=0 and r like '42501%', r||' rows='||n);
  -- E02 positive: the free event, exactly as event_ticket_screen.dart _register does
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-F','confirmed')$q$, FEV, M));
  insert into res values ('E02 a member registers for a free event as the app does (positive control)', r='ok/n=1', r);
  -- E03 positive: the webhook's paid grant (service path): upsert on (event_id,user_id) with paid
  insert into public.payments(user_id,kind,event_id,amount_cents,currency,status) values (C,'event_ticket',PEV,2500,'usd','paid') returning id into pay;
  r := pg_temp.run_svc(format($q$insert into public.event_registrations(event_id,user_id,status,paid,payment_id) values (%L,%L,'registered',true,%L) on conflict (event_id,user_id) do update set paid=excluded.paid, payment_id=excluded.payment_id$q$, PEV, C, pay));
  select count(*) into n from public.event_registrations where event_id=PEV and user_id=C and paid;
  insert into res values ('E03 the webhook''s paid registration still lands (service path, positive control)', r='ok/n=1' and n=1, r||' paid_rows='||n);
  -- E04 an event whose is_free is NULL: the app reads it as free (event_ticket_screen.dart `is_free ?? true`)
  -- and offers Register, and create-checkout will not sell it a ticket -- refusing it left no way in (R1-5)
  insert into public.events(id,title,event_date,vendor_id,status,is_free,price) values
    ('f1100000-0000-0000-0000-00000000ee03','Legacy event',now()+interval '9 days','f1100000-0000-0000-0000-0000000000e1','published',null,0);
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-N','confirmed')$q$, 'f1100000-0000-0000-0000-00000000ee03', M));
  insert into res values ('E04 a member registers for an event whose is_free is NULL, as the app offers (R1-5)', r='ok/n=1', r);
  -- E05 (Phase 6 WP2 mutant P13): on its own free registration a member cannot claim it is paid, nor attach a
  -- payment (here the webhook's real payment row from E03) -- 205/214 reset paid and payment_id.
  r := pg_temp.run_as(C, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status,paid,payment_id) values (%L,%L,'TKT-P','confirmed',true,%L)$q$, FEV, C, pay));
  insert into res values ('E05 a member''s own registration is never stored as paid or bound to a payment (K-04)',
    r='ok/n=1' and (select not paid and payment_id is null from public.event_registrations where event_id=FEV and user_id=C),
    r||(select ' paid='||paid||' payment='||coalesce(payment_id::text,'null') from public.event_registrations where event_id=FEV and user_id=C));
end $$;

-- ============================================================================================
-- 215 · no way to 'completed' through a NULL status (R3-D4)
-- ============================================================================================
do $$
declare
  M constant uuid := 'f1100000-0000-0000-0000-0000000000a1';
  r text; x text; n int; sid uuid;
begin
  -- W15 INSERT with status NULL and a ten-hour... day-long duration
  r := pg_temp.run_as(M, $q$insert into public.workout_sessions(user_id,workout_id,workout_title,status,duration_seconds) values ('f1100000-0000-0000-0000-0000000000a1','wk-null','Null',null,86400)$q$);
  select count(*) into n from public.workout_sessions where user_id=M and workout_id='wk-null';
  insert into res values ('W15 a member cannot insert a session with no status (R3-D4)', n=0 and r like '42501%', r||' rows='||n);
  -- W16 in_progress -> NULL -> completed (the 207 bypass, in two updates)
  sid := 'f1100000-0000-0000-0000-00000000f516';
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,elapsed_seconds) values (%L,%L,'wk-a','A','in_progress',0)$q$, sid, M));
  x := pg_temp.run_as(M, format($q$update public.workout_sessions set status=null, duration_seconds=86400 where id=%L$q$, sid));
  r := r||' / '||x||' / '||pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed' where id=%L$q$, sid));
  select coalesce(status,'NULL')||':'||coalesce(duration_seconds::text,'-')||':'||coalesce(completed_at::text,'none') into x from public.workout_sessions where id=sid;
  -- the NULL step is refused; the completion that follows is the ordinary one (server-stamped,
  -- duration clamped to the seconds the session has existed), never the client's 86400 with no completed_at
  select count(*) into n from public.workout_sessions where id=sid
     and (duration_seconds is distinct from 86400) and (status <> 'completed' or completed_at is not null);
  insert into res values ('W16 a session cannot be completed by way of a NULL status (R3-D4)', n=1 and r like 'ok/n=1 / 42501%', r||' now='||x);
  -- W17 a member's INSERT does not carry its own duration
  sid := 'f1100000-0000-0000-0000-00000000f517';
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,duration_seconds) values (%L,%L,'wk-b','B','in_progress',86400)$q$, sid, M));
  select duration_seconds into n from public.workout_sessions where id=sid;
  insert into res values ('W17 a new session starts with no measured duration (R3-D4)', r='ok/n=1' and coalesce(n,0)=0, r||' duration='||coalesce(n::text,'NULL'));
  -- W18 positive: the app's completion still works (in_progress -> completed, workout_session_store completeSession)
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed', completed_at=now(), duration_seconds=5 where id=%L$q$, sid));
  select status into x from public.workout_sessions where id=sid;
  insert into res values ('W18 completing a session in progress still works (positive control)', r='ok/n=1' and x='completed', r||' now='||x);
  -- W19 positive: an abandoned session (the I-WRK-01 fixture's insert) still inserts
  r := pg_temp.run_as(M, $q$insert into public.workout_sessions(user_id,workout_id,workout_title,status) values ('f1100000-0000-0000-0000-0000000000a1','wk-ab','Ab','abandoned')$q$);
  insert into res values ('W19 an abandoned session still inserts (positive control)', r='ok/n=1', r);
  -- W20 a legacy session with NO status (written before 215, here by the service path) is completed by
  -- the member: not in progress, so not completable (215's "only from in_progress"; review R1-9, mutant M09)
  sid := 'f1100000-0000-0000-0000-00000000f520';
  insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,duration_seconds,started_at)
  values (sid, M, 'wk-legacy', 'Legacy', null, 86400, now()-interval '2 days');
  r := pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed' where id=%L$q$, sid));
  select coalesce(status,'NULL') into x from public.workout_sessions where id=sid;
  insert into res values ('W20 a session that is not in progress (legacy NULL status) cannot be completed (215)', x='NULL' and r like '42501%', r||' now='||x);
end $$;

-- ============================================================================================
-- 216 · a penalty this month is taken from this month (R3-D8)
-- ============================================================================================
do $$
declare
  M constant uuid := 'f1100000-0000-0000-0000-0000000000a1';
  last_p text := to_char(now() - interval '1 month', 'YYYY-MM');
  this_p text := to_char(now(), 'YYYY-MM');
  r text; n int; cyc int;
begin
  delete from public.score_cycles where user_id=M;
  delete from public.user_scores where user_id=M;
  insert into public.score_cycles(user_id,period,score) values (M,last_p,5000);
  insert into public.user_scores(user_id,current_period,current_cycle_score,lifetime_score) values (M,last_p,5000,5000);
  -- P01 the first score event of the month is a penalty -- the app's own (active_workout_screen.dart:
  -- ScoreEngine.idleTimePenalty, 5 points; since 237 only a penalty in score_rules exists)
  r := pg_temp.run_as(M, $q$select public.penalize_points('workouts','idle_penalty',5,null)$q$);
  select current_cycle_score into n from public.user_scores where user_id=M;
  select score into cyc from public.score_cycles where user_id=M and period=this_p;
  insert into res values ('P01 a penalty on the 1st does not carry last month''s 5000 into this month (R3-D8)', n=0 and n=coalesce(cyc,-1), r||' current_cycle='||n||' this_month_row='||coalesce(cyc::text,'none'));
  -- P02 lifetime is still reduced, and an award afterwards still adds to this month (positive control)
  -- (an award in the app's own shape, ScoreEngine.proteinGoalHit: 15 points, key protein:<device day>;
  --  since 237 the points are the rule's and an award needs its own key)
  r := pg_temp.run_as(M, format($q$select public.award_points('nutrition','protein_goal',15,null,null,%L)$q$,
         'protein:'||to_char((now() at time zone 'UTC')::date, 'YYYY-MM-DD')));
  select current_cycle_score + 0*lifetime_score, lifetime_score into n, cyc from public.user_scores where user_id=M;
  insert into res values ('P02 lifetime keeps the penalty and an award counts this month (positive control)', n=15 and cyc=5010, r||' cycle='||n||' lifetime='||cyc);
end $$;

-- ============================================================================================
-- 217 · a client's own action item is the client's (R3-D12)
-- ============================================================================================
do $$
declare
  K  constant uuid := 'f1100000-0000-0000-0000-0000000000c1';
  K2 constant uuid := 'f1100000-0000-0000-0000-0000000000c2';
  C  constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  r text; x text; n int;
begin
  -- C's coach is now K2 (R04 ended C's relationship with K above).
  insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values (K2, C, 'active', 'coach');
  -- AI01 a client writes an item "from a coach" it has no active relationship with
  r := pg_temp.run_as(C, format($q$insert into public.action_items(client_id,coach_id,title,points,created_by) values (%L,%L,'Forged',500,'coach')$q$, C, K));
  select count(*) into n from public.action_items where client_id=C and coach_id=K;
  insert into res values ('AI01 a client cannot put an item in an unrelated coach''s list (R3-D12)', n=0 and r like '42501%', r||' rows='||n);
  -- AI02 a client writes an item naming its OWN coach as coach-created
  r := pg_temp.run_as(C, format($q$insert into public.action_items(client_id,coach_id,title,created_by) values (%L,%L,'Self note','coach')$q$, C, K2));
  select string_agg(created_by, ',') into x from public.action_items where client_id=C and title='Self note';
  insert into res values ('AI02 a client''s own item is created_by client, never coach (R3-D12)', r='ok/n=1' and x='client', r||' created_by='||coalesce(x,'none'));
  -- AI03 a client's own item with no coach: created_by forced to client
  r := pg_temp.run_as(C, format($q$insert into public.action_items(client_id,title,created_by) values (%L,'Drink water','ai')$q$, C));
  select string_agg(created_by, ',') into x from public.action_items where client_id=C and title='Drink water';
  insert into res values ('AI03 a client cannot write an item as the AI (R3-D12)', r='ok/n=1' and x='client', r||' created_by='||coalesce(x,'none'));
  -- AI04 positive: the coach assigns as the app does (action_item_service.dart assignActionItem)
  r := pg_temp.run_as(K2, format($q$insert into public.action_items(client_id,coach_id,title,description,category,points,created_by,status) values (%L,%L,'Walk 8k','','daily',10,'coach','pending')$q$, C, K2));
  select string_agg(created_by, ',') into x from public.action_items where client_id=C and title='Walk 8k';
  insert into res values ('AI04 a coach assigns an item to its active client, created_by coach (positive control)', r='ok/n=1' and x='coach', r||' created_by='||coalesce(x,'none'));
  -- AI05 positive: the service path (AI) is unchanged
  insert into public.action_items(client_id,title,created_by) values (C,'AI plan step','ai');
  select count(*) into n from public.action_items where client_id=C and title='AI plan step' and created_by='ai';
  insert into res values ('AI05 the service path still writes ai items (positive control)', n=1, 'rows='||n);
end $$;

-- 217 (Phase 5 hardening, review R1-2): what an item IS stays as its author wrote it. A client UPDATE
-- (policy "client updates own action items", USING only) could re-point, re-attribute and re-word it.
-- The app's client writes are status / completed_at / proof_url / client_notes only
-- (action_item_service.dart completeActionItem, reopen).
do $$
declare
  K  constant uuid := 'f1100000-0000-0000-0000-0000000000c1';
  K2 constant uuid := 'f1100000-0000-0000-0000-0000000000c2';
  C  constant uuid := 'f1100000-0000-0000-0000-0000000000b1';
  M  constant uuid := 'f1100000-0000-0000-0000-0000000000a1';
  IX constant uuid := 'f1100000-0000-0000-0000-0000000a1006';
  IO constant uuid := 'f1100000-0000-0000-0000-0000000a1007';
  r text; x text; landed text := ''; col text; val text;
begin
  -- K2 (C's active coach since the 217 block) assigns IX as the app does
  r := pg_temp.run_as(K2, format($q$insert into public.action_items(id,client_id,coach_id,title,description,category,points,created_by,status) values (%L,%L,%L,'Walk 20 min','after lunch','daily',10,'coach','pending')$q$, IX, C, K2));
  -- AI06 each descriptive column of the coach's item, one at a time, as the client
  foreach col in array array['coach_id','created_by','client_id','title','description','category','due_date'] loop
    val := case col when 'coach_id' then quote_literal(K) when 'created_by' then '''client''' when 'client_id' then quote_literal(M)
                    when 'title' then '''Your coach says: send ID to evil.example''' when 'description' then '''changed'''
                    when 'category' then '''weekly''' else '''2030-01-01''' end;
    x := pg_temp.run_as(C, format('update public.action_items set %I = %s where id=%L', col, val, IX));
    if x not like '42501%' then landed := landed || col || '(' || x || ') '; end if;
  end loop;
  select coach_id||'/'||created_by||'/'||client_id||'/'||title||'/'||description||'/'||category||'/'||coalesce(due_date::text,'-') into x
    from public.action_items where id=IX;
  insert into res values ('AI06 a client cannot rewrite its coach''s item: coach_id, created_by, client_id, title, description, category, due_date (R1-2)',
    r='ok/n=1' and landed='' and x = K2||'/coach/'||C||'/Walk 20 min/after lunch/daily/-', 'assign:'||r||' landed:'||coalesce(nullif(landed,''),'none')||' row='||x);
  -- AI07 a client's own item is re-attributed to a coach it has never worked with (R1-2 repro)
  r := pg_temp.run_as(C, format($q$insert into public.action_items(id,client_id,title,created_by) values (%L,%L,'x','client')$q$, IO, C));
  x := pg_temp.run_as(C, format($q$update public.action_items set created_by='coach', coach_id=%L, title='Your coach says: send ID to evil.example' where id=%L$q$, K, IO));
  select created_by||'/'||coalesce(coach_id::text,'none') into val from public.action_items where id=IO;
  insert into res values ('AI07 a client cannot turn its own item into a coach''s item in another coach''s list (R1-2)', r='ok/n=1' and x like '42501%' and val='client/none', r||' / '||x||' row='||val);
  -- AI08 positive: the client completes and reopens the coach's item exactly as the app does
  r := pg_temp.run_as(C, format($q$update public.action_items set status='completed', completed_at=now(), proof_url='p/1.jpg', client_notes='done' where id=%L and client_id=%L$q$, IX, C));
  x := pg_temp.run_as(C, format($q$update public.action_items set status='pending', completed_at=null where id=%L and client_id=%L$q$, IX, C));
  insert into res values ('AI08 the client completes and reopens an item as the app does (positive control)', r='ok/n=1' and x='ok/n=1', r||' / '||x);
  -- AI09 positive: the coach still edits its own item
  r := pg_temp.run_as(K2, format($q$update public.action_items set title='Walk 30 min', due_date='2030-02-02' where id=%L$q$, IX));
  insert into res values ('AI09 the coach still edits its own item (positive control)', r='ok/n=1', r);
  -- AI10 OBSERVATION: points stay client-writable. Freezing them is owner decision R3-D12 (variant drafted
  -- in docs/proposals/R3_D12_ACTION_ITEM_POINTS_FREEZE_VARIANT.sql, NOT active).
  r := pg_temp.run_as(C, format($q$update public.action_items set points=5000 where id=%L$q$, IX));
  insert into res values ('AI10 OBS a client''s write of points is not refused here (owner gate R3-D12)', true, r);
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
