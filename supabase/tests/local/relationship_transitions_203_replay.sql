-- Migration 203 regression harness: the coach-client relationship state machine.
-- LOOPBACK replay only; one transaction, always ROLLED BACK. Output: PASS|id|detail / FAIL|id|detail.
-- On 000-202 the defect rows FAIL (that is the reproduction); on 000-203 every row PASSes.
-- Writes are made exactly as PostgREST would make them for a signed-in caller (role
-- authenticated + request.jwt.claims), so nothing here depends on the Flutter client.
-- The coach's health-data read (weekly_checkins) is checked after the transitions that matter.
\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;
grant execute on function public.gen_random_bytes(integer) to authenticated; -- as on Supabase

create function pg_temp.run_as(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.reads(coach uuid, client uuid) returns int language plpgsql as $$
declare n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',coach,'role','authenticated')::text, true);
  set local role authenticated;
  select count(*) into n from public.weekly_checkins where user_id = client;
  reset role; perform set_config('request.jwt.claims', '', true);
  return n;
end $$;
create function pg_temp.st(coach uuid, client uuid) returns text language sql as $$
  select coalesce((select status from public.coach_client_relationships where coach_id=coach and client_id=client),'none') $$;

-- K, K2 coaches; CL a client who requests K; RJ a client K rejected; SV a client with an
-- active relationship ended by billing; IV an invitee.
insert into auth.users(id,email,email_confirmed_at) values
  ('2b300000-0000-0000-0000-0000000000c1','r203-coach@local',now()),
  ('2b300000-0000-0000-0000-0000000000c2','r203-other-coach@local',now()),
  ('2b300000-0000-0000-0000-0000000000d1','r203-client@local',now()),
  ('2b300000-0000-0000-0000-0000000000d2','r203-rejected@local',now()),
  ('2b300000-0000-0000-0000-0000000000d3','r203-billing@local',now()),
  ('2b300000-0000-0000-0000-0000000000d4','r203-invitee@local',now()),
  ('2b300000-0000-0000-0000-0000000000e9','r203-stranger@local',now())   -- a member party to no relationship (R27)
on conflict (id) do nothing;
update public.user_profiles set role='coach'
 where id in ('2b300000-0000-0000-0000-0000000000c1','2b300000-0000-0000-0000-0000000000c2');
-- When the B5-R option B/C draft is present (coach_eligibility exists), a coach must be approved
-- before any relationship with it can become active; this harness tests the state machine, not
-- vetting, so its coaches are approved. A no-op on the migrations as authored.
do $elig$ begin
  if to_regclass('public.coach_eligibility') is not null then
    execute $q$insert into public.coach_eligibility(coach_id, status) select id, 'approved' from public.user_profiles where role = 'coach'
               on conflict (coach_id) do update set status = 'approved'$q$;
  end if;
end $elig$;
insert into public.weekly_checkins(user_id, week_number, week_start_date, status, notes)
values ('2b300000-0000-0000-0000-0000000000d1', 1, current_date, 'submitted', 'r203 private note');

do $$
declare
  K  constant uuid := '2b300000-0000-0000-0000-0000000000c1';
  K2 constant uuid := '2b300000-0000-0000-0000-0000000000c2';
  CL constant uuid := '2b300000-0000-0000-0000-0000000000d1';
  RJ constant uuid := '2b300000-0000-0000-0000-0000000000d2';
  SV constant uuid := '2b300000-0000-0000-0000-0000000000d3';
  IV constant uuid := '2b300000-0000-0000-0000-0000000000d4';
  r text; at0 timestamptz; by0 text;
  upd constant text := $q$update public.coach_client_relationships set status=%L where coach_id=%L and client_id=%L$q$;
begin
  -- creation and approval (the app's own request shapes)
  r := pg_temp.run_as(K, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (%L,%L,'active','coach')$q$, CL, K));
  insert into res values ('R01 a coach cannot create an ACTIVE relationship', pg_temp.st(K,CL)='none', r);
  r := pg_temp.run_as(CL, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by,request_message,pending_at) values (%L,%L,'pending','client','hi',now()) on conflict (client_id,coach_id) do update set status=excluded.status, initiated_by=excluded.initiated_by, request_message=excluded.request_message, pending_at=excluded.pending_at$q$, CL, K));
  insert into res values ('R02 requestCoach (app upsert shape): pending, no access yet', pg_temp.st(K,CL)='pending' and pg_temp.reads(K,CL)=0, r||' reads='||pg_temp.reads(K,CL));
  r := pg_temp.run_as(K2, format(upd, 'active', K, CL));
  insert into res values ('R03 another coach cannot touch the row', pg_temp.st(K,CL)='pending', r);
  r := pg_temp.run_as(K, format($q$update public.coach_client_relationships set status='active', activated_at=now() where coach_id=%L and client_id=%L and status='pending'$q$, K, CL));
  insert into res values ('R04 approveRequest (app shape): access', pg_temp.st(K,CL)='active' and pg_temp.reads(K,CL)=1, r||' reads='||pg_temp.reads(K,CL));
  r := pg_temp.run_as(K, format($q$update public.coach_client_relationships set status='active', activated_at=now() where coach_id=%L and client_id=%L and status='pending'$q$, K, CL));
  insert into res values ('R05 a duplicate approve changes nothing', r='ok:0' and pg_temp.st(K,CL)='active', r);

  -- the client ends: the central rule
  r := pg_temp.run_as(CL, format($q$update public.coach_client_relationships set status='cancelled', cancelled_by='coach', cancel_reason='other', cancelled_at='2000-01-01' where client_id=%L and coach_id=%L and status='active'$q$, CL, K));
  select cancelled_at, cancelled_by into at0, by0 from public.coach_client_relationships where coach_id=K and client_id=CL;
  insert into res values ('R06 cancelCoach (app shape): access ends at once; the end is stamped by the server',
    pg_temp.st(K,CL)='cancelled' and pg_temp.reads(K,CL)=0 and by0='client' and at0 > now() - interval '1 hour',
    r||' by='||coalesce(by0,'null')||' at='||coalesce(at0::text,'null'));
  r := pg_temp.run_as(CL, format($q$update public.coach_client_relationships set status='cancelled' where client_id=%L and coach_id=%L and status='active'$q$, CL, K));
  insert into res values ('R07 a duplicate end changes nothing', r='ok:0' and pg_temp.st(K,CL)='cancelled', r);
  r := pg_temp.run_as(K, format(upd, 'active', K, CL));
  insert into res values ('R08 CENTRAL: a coach cannot re-activate a relationship the client ended',
    pg_temp.st(K,CL)='cancelled' and pg_temp.reads(K,CL)=0, r||' state='||pg_temp.st(K,CL)||' reads='||pg_temp.reads(K,CL));
  r := pg_temp.run_as(K, format(upd, 'pending', K, CL)) || '/' || pg_temp.run_as(K, format(upd, 'active', K, CL));
  insert into res values ('R09 nor by replaying the request (pending, then approve)', pg_temp.st(K,CL)='cancelled', r);
  r := pg_temp.run_as(K, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (%L,%L,'pending','coach') on conflict (client_id,coach_id) do update set status='active'$q$, CL, K));
  insert into res values ('R10 nor through an upsert', pg_temp.st(K,CL)='cancelled', r);
  -- (fixture) the end lies in the past, so a re-stamp to now() is visible: inside one transaction
  -- now() never moves, and comparing with the end taken at R06 cannot tell pinned from re-stamped
  -- (independent review F, F7).
  update public.coach_client_relationships set cancelled_at='2003-03-03' where coach_id=K and client_id=CL;
  at0 := '2003-03-03';
  r := pg_temp.run_as(K, format($q$update public.coach_client_relationships set request_message='still here?' where coach_id=%L and client_id=%L$q$, K, CL));
  insert into res values ('R11b a coach edit to another column does not move the end (the webhook would refuse a genuine re-purchase) (F7)',
    (select cancelled_at = at0 and cancelled_by = 'client' from public.coach_client_relationships where coach_id=K and client_id=CL),
    r||' at='||(select coalesce(cancelled_at::text,'null') from public.coach_client_relationships where coach_id=K and client_id=CL));
  r := pg_temp.run_as(K, format($q$update public.coach_client_relationships set cancelled_at='1999-01-01', cancelled_by='client' where coach_id=%L and client_id=%L$q$, K, CL));
  insert into res values ('R11 a coach cannot rewrite when or by whom coaching ended (the webhook reads cancelled_at)',
    (select cancelled_at = at0 and cancelled_by = 'client' from public.coach_client_relationships where coach_id=K and client_id=CL), r);
  r := pg_temp.run_as(CL, format($q$update public.coach_client_relationships set cancelled_at='1998-01-01' where coach_id=%L and client_id=%L$q$, K, CL));
  insert into res values ('R12 nor can the client', (select cancelled_at = at0 from public.coach_client_relationships where coach_id=K and client_id=CL), r);
  r := pg_temp.run_as(K, format($q$update public.coach_client_relationships set status='suspended' where coach_id=%L and client_id=%L$q$, K, CL))
       || '/' || pg_temp.run_as(CL, format($q$update public.coach_client_relationships set status='suspended' where coach_id=%L and client_id=%L$q$, K, CL));
  insert into res values ('R13 neither party writes suspended', pg_temp.st(K,CL)='cancelled', r);
  r := pg_temp.run_as(K, format($q$delete from public.coach_client_relationships where coach_id=%L and client_id=%L$q$, K, CL));
  insert into res values ('R14 a party cannot delete the relationship row', pg_temp.st(K,CL)='cancelled', r);

  -- a rejected request
  insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (RJ,K,'pending','client');
  r := pg_temp.run_as(K, format($q$update public.coach_client_relationships set status='rejected' where coach_id=%L and client_id=%L and status='pending'$q$, K, RJ));
  insert into res values ('R15 declineRequest (app shape) still works', pg_temp.st(K,RJ)='rejected', r);
  r := pg_temp.run_as(K, format(upd, 'active', K, RJ));
  insert into res values ('R16 a coach cannot re-activate a request it rejected', pg_temp.st(K,RJ)='rejected', r);

  -- a coach ends; then cannot restore
  insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (SV,K2,'active','client');
  r := pg_temp.run_as(K2, format(upd, 'cancelled', K2, SV));
  insert into res values ('R17 a coach ends an active relationship', pg_temp.st(K2,SV)='cancelled'
    and (select cancelled_by from public.coach_client_relationships where coach_id=K2 and client_id=SV)='coach', r);
  r := pg_temp.run_as(K2, format(upd, 'active', K2, SV));
  insert into res values ('R18 a coach who ended it cannot restore it', pg_temp.st(K2,SV)='cancelled', r);

  -- alternate paths
  insert into public.coach_invites(coach_id,invitee_email,token,status,expires_at) values (K,'r203-client@local','r203-tok','pending',now()+interval '1 day');
  r := pg_temp.run_as(K, $q$select public.accept_coach_invite('r203-tok')$q$);
  insert into res values ('R19 the coach cannot use accept_coach_invite to restore it (only the invitee redeems)', pg_temp.st(K,CL)='cancelled', r);

  -- decision 1 (OWNER POLICY, unchanged by 203): the client may restore its own relationship
  r := pg_temp.run_as(CL, format(upd, 'active', K, CL));
  insert into res values ('R20 decision 1 unchanged: the client may restore its own relationship (data sharing)',
    pg_temp.st(K,CL)='active' and pg_temp.reads(K,CL)=1
    and (select activated_by from public.coach_client_relationships where coach_id=K and client_id=CL)='client', r);

  -- the service path (Stripe webhook shapes)
  begin
    -- (fixture) an OLD end time left on the row: a stale value must not survive a new end
    update public.coach_client_relationships set cancelled_at='2001-01-01' where client_id=CL and coach_id=K;
    update public.coach_client_relationships set status='cancelled', cancelled_by='billing', cancel_reason='subscription_ended'
     where client_id=CL and coach_id=K and status='active';
    insert into res values ('R21 webhook subscription end keeps its own billing label and gets a server time, not a stale one',
      (select cancelled_by='billing' and cancelled_at > now() - interval '1 hour' from public.coach_client_relationships where coach_id=K and client_id=CL),
      (select 'by='||coalesce(cancelled_by,'null')||' at='||coalesce(cancelled_at::text,'null') from public.coach_client_relationships where coach_id=K and client_id=CL));
    insert into public.coach_client_relationships(client_id,coach_id,status) values (IV,K,'active')
      on conflict (client_id,coach_id) do update set status='active';
    insert into res values ('R22 webhook activation (service upsert) still works', pg_temp.st(K,IV)='active', 'ok');
  exception when others then
    insert into res values ('R21/R22 service path', false, sqlstate||':'||sqlerrm);
  end;

  -- Independent review E (E1, E8): the cancellation record cannot be planted, kept or rewritten
  r := pg_temp.run_as(K2, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by,cancelled_at,cancelled_by,cancel_reason) values (%L,%L,'pending','coach','1971-01-01','client','planted')$q$, RJ, K2));
  insert into res values ('R23 a coach cannot plant an end record on a new row (E1)',
    (select cancelled_at is null and cancelled_by is null and cancel_reason is null from public.coach_client_relationships where coach_id=K2 and client_id=RJ), r);
  -- client ends -> (fixture: that end lies in the past) -> client restores -> the service ends it without a time
  insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (IV,K2,'active','client');
  r := pg_temp.run_as(IV, format($q$update public.coach_client_relationships set status='cancelled', cancel_reason='other', cancel_reason_custom='moving' where coach_id=%L and client_id=%L$q$, K2, IV));
  update public.coach_client_relationships set cancelled_at='2002-02-02' where coach_id=K2 and client_id=IV;  -- (fixture)
  r := r || '/' || pg_temp.run_as(IV, format(upd, 'active', K2, IV));
  insert into res values ('R25 leaving cancelled clears the old end record (E1)',
    (select status='active' and cancelled_at is null and cancelled_by is null and cancel_reason is null and cancel_reason_custom is null
       from public.coach_client_relationships where coach_id=K2 and client_id=IV),
    r||(select ' reason='||coalesce(cancel_reason,'null')||'/'||coalesce(cancel_reason_custom,'null') from public.coach_client_relationships where coach_id=K2 and client_id=IV));
  update public.coach_client_relationships set status='cancelled' where coach_id=K2 and client_id=IV;  -- service end, no time given
  insert into res values ('R24 a service end without a time gets the server''s time and label, never the stale end (E1)',
    (select cancelled_at > now() - interval '1 hour' and cancelled_by='system' from public.coach_client_relationships where coach_id=K2 and client_id=IV),
    (select 'by='||coalesce(cancelled_by,'null')||' at='||coalesce(cancelled_at::text,'null') from public.coach_client_relationships where coach_id=K2 and client_id=IV));
  -- the client ends with a reason; the coach rewrites it
  insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (SV,K,'active','client');
  r := pg_temp.run_as(SV, format($q$update public.coach_client_relationships set status='cancelled', cancel_reason='privacy' where coach_id=%L and client_id=%L$q$, K, SV));
  r := r || '/' || pg_temp.run_as(K, format($q$update public.coach_client_relationships set cancel_reason='client was abusive' where coach_id=%L and client_id=%L$q$, K, SV));
  insert into res values ('R26 a coach cannot rewrite the client''s reason for ending (E8)',
    (select cancel_reason='privacy' from public.coach_client_relationships where coach_id=K and client_id=SV), r);
  -- R27 (Phase 6 WP2 mutant A11): the third-party barrier is 113's UPDATE policy (parties only). An UNQUALIFIED
  -- update reads no row, so SELECT policies do not filter it; only that UPDATE policy stops a stranger ending every
  -- relationship at once (203's trigger lets a non-party through, for definer functions acting for someone else).
  create temp table r27_before as select id, status from public.coach_client_relationships;
  r := pg_temp.run_as('2b300000-0000-0000-0000-0000000000e9', $q$update public.coach_client_relationships set status = 'cancelled'$q$);
  insert into res values ('R27 a stranger''s unqualified UPDATE ends no relationship (113''s parties-only UPDATE policy)',
    r = 'ok:0' and not exists (select 1 from public.coach_client_relationships c join r27_before b using (id) where c.status is distinct from b.status),
    r||' changed='||(select count(*) from public.coach_client_relationships c join r27_before b using (id) where c.status is distinct from b.status));
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
