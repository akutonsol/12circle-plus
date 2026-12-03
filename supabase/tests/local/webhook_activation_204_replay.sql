-- Migration 204 regression harness: the Stripe webhook's paid activation, decided and written in
-- one statement (public.activate_paid_relationship). LOOPBACK replay only; one transaction,
-- always ROLLED BACK. Output: PASS|id|detail / FAIL|id|detail.
-- On 000-203 every row FAILs (the function does not exist: 42883); on 000-204 every row PASSes.
-- The rule tested is the one stripe-webhook/activation_gate.mjs activationDecision documents --
-- unchanged by 204. Rows A04/A05 pin today's rule for rejected/suspended rows (review F F6 is an
-- OWNER decision); if the owner changes it, those rows change with it, deliberately.
-- The two-session races (and the old two-request shape as EVIDENCE) are in the .sh.
\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated, service_role;
grant execute on function public.gen_random_bytes(integer) to authenticated; -- as on Supabase

-- the webhook's call, exactly as PostgREST makes it for the service-role key (no sub claim)
create function pg_temp.svc(c uuid, k uuid, at timestamptz) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  set local role service_role;
  begin r := public.activate_paid_relationship(c, k, at); exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.as_user(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.as_anon(stmt text) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  set local role anon;
  begin execute stmt; r := 'ok'; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.row(c uuid, k uuid) returns text language sql as $$
  select coalesce((select status||' by='||coalesce(cancelled_by,'null')||' reason='||coalesce(cancel_reason,'null')
                          ||' custom='||coalesce(cancel_reason_custom,'null')||' at='||coalesce(cancelled_at::text,'null')
                     from public.coach_client_relationships where client_id=c and coach_id=k),'none') $$;
create function pg_temp.seed(c uuid, k uuid, st text, at timestamptz, by text, why text) returns void language sql as $$
  insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by,cancelled_at,cancelled_by,cancel_reason)
  values (c,k,st,'client',at,by,why) $$;

insert into auth.users(id,email,email_confirmed_at)
select ('2c400000-0000-0000-0000-0000000000'||lpad(n::text,2,'0'))::uuid, 'w204-'||n||'@local', now()
  from generate_series(1,30) n
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id = '2c400000-0000-0000-0000-000000000001';
-- When the B5-R option B/C draft is present (coach_eligibility exists), a coach must be approved
-- before any relationship with it can become active; this harness tests the state machine, not
-- vetting, so its coaches are approved. A no-op on the migrations as authored.
do $elig$ begin
  if to_regclass('public.coach_eligibility') is not null then
    execute $q$insert into public.coach_eligibility(coach_id, status) select id, 'approved' from public.user_profiles where role = 'coach'
               on conflict (coach_id) do update set status = 'approved'$q$;
  end if;
end $elig$;

do $$
declare
  K   constant uuid := '2c400000-0000-0000-0000-000000000001';
  c   uuid;
  r   text; r2 text; before text; n int;
  pre constant timestamptz := now() - interval '1 hour';   -- a purchase from before "now"
  post constant timestamptz := now() + interval '1 hour';  -- a purchase from after "now"
  cl  constant text := $q$update public.coach_client_relationships set status='cancelled', cancel_reason='other', cancel_reason_custom='moving' where client_id=%L and coach_id=%L and status='active'$q$;
begin
  -- A01 no row yet: the purchase creates an active relationship with no end record
  c := '2c400000-0000-0000-0000-000000000002';
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A01 no relationship yet: the purchase creates it, active, with no end record',
    r='activated' and pg_temp.row(c,K) like 'active by=null reason=null custom=null at=null', r||' '||pg_temp.row(c,K));
  r := pg_temp.svc(c, K, pre);
  select count(*) into n from public.coach_client_relationships where client_id=c and coach_id=K;
  insert into res values ('A02 a redelivered event is a no-op: still one active row',
    r='activated' and n=1 and pg_temp.row(c,K) like 'active %', r||' rows='||n);

  -- A03 pending -> active (unchanged rule)
  c := '2c400000-0000-0000-0000-000000000003';
  perform pg_temp.seed(c, K, 'pending', null, null, null);
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A03 pending: the purchase activates (unchanged rule)', r='activated' and pg_temp.row(c,K) like 'active %', r||' '||pg_temp.row(c,K));

  -- A04/A05 rejected / suspended -> active: TODAY'S rule, pinned (review F F6 is the owner's)
  c := '2c400000-0000-0000-0000-000000000004';
  perform pg_temp.seed(c, K, 'rejected', null, null, null);
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A04 rejected: the purchase activates -- unchanged rule, owner decision F6', r='activated' and pg_temp.row(c,K) like 'active %', r||' '||pg_temp.row(c,K));
  c := '2c400000-0000-0000-0000-000000000005';
  perform pg_temp.seed(c, K, 'suspended', null, null, null);
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A05 suspended: the purchase activates -- unchanged rule, owner decision F6', r='activated' and pg_temp.row(c,K) like 'active %', r||' '||pg_temp.row(c,K));

  -- A06 the client ends (app shape, server-stamped by 203), then a purchase from BEFORE the end
  c := '2c400000-0000-0000-0000-000000000006';
  perform pg_temp.seed(c, K, 'active', null, null, null);
  r2 := pg_temp.as_user(c, format(cl, c, K));
  before := pg_temp.row(c,K);
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A06 a purchase from before the client''s end leaves it, and the whole end record survives',
    r like 'left:%' and pg_temp.row(c,K)=before and before like 'cancelled by=client reason=other custom=moving at=%',
    r2||' '||r||' '||pg_temp.row(c,K));
  r := pg_temp.svc(c, K, timestamptz '2001-01-01');
  insert into res values ('A07 a stale purchase (years old) is left too', r like 'left:%' and pg_temp.row(c,K)=before, r);
  r := pg_temp.svc(c, K, now());
  insert into res values ('A08 a purchase at the very instant of the end is not "before" it: activates (the rule is strictly later)',
    r='activated' and pg_temp.row(c,K) like 'active by=null reason=null custom=null at=null', r||' '||pg_temp.row(c,K));

  -- A09 client ends, then pays again (purchase AFTER the end): re-activates, old record cleared by 203
  c := '2c400000-0000-0000-0000-000000000007';
  perform pg_temp.seed(c, K, 'active', null, null, null);
  r2 := pg_temp.as_user(c, format(cl, c, K));
  r := pg_temp.svc(c, K, post);
  insert into res values ('A09 a purchase after the end re-activates and the old end record is cleared',
    r='activated' and pg_temp.row(c,K) like 'active by=null reason=null custom=null at=null', r2||' '||r||' '||pg_temp.row(c,K));

  -- A10 legacy cancelled row with no end time: activates (unchanged; owner decision)
  c := '2c400000-0000-0000-0000-000000000008';
  perform pg_temp.seed(c, K, 'cancelled', null, 'client', 'legacy');
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A10 a legacy ended row with no end time activates -- unchanged rule, owner decision', r='activated' and pg_temp.row(c,K) like 'active %', r||' '||pg_temp.row(c,K));

  -- A11 the billing end (subscription.deleted, service path), then a late checkout redelivery
  c := '2c400000-0000-0000-0000-000000000009';
  perform pg_temp.seed(c, K, 'active', null, null, null);
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  set local role service_role;
  update public.coach_client_relationships set status='cancelled', cancelled_by='billing', cancel_reason='subscription_ended', cancelled_at=now()
   where client_id=c and coach_id=K and status='active';
  reset role; perform set_config('request.jwt.claims', '', true);
  before := pg_temp.row(c,K);
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A11 a late checkout after the billing end leaves it, record intact',
    r like 'left:%' and pg_temp.row(c,K)=before and before like 'cancelled by=billing reason=subscription_ended %', r||' '||before);

  -- A12 missing arguments are refused, nothing written
  c := '2c400000-0000-0000-0000-000000000010';
  perform pg_temp.seed(c, K, 'active', null, null, null);
  r2 := pg_temp.as_user(c, format(cl, c, K));
  before := pg_temp.row(c,K);
  r := pg_temp.svc(c, K, null);
  insert into res values ('A12 a NULL purchase time is refused (22004), never read as "no end"', r='22004' and pg_temp.row(c,K)=before, r);
  r := pg_temp.svc(null, K, pre);
  r2 := pg_temp.svc(c, null, pre);
  insert into res values ('A13 a NULL client or coach is refused (22004)', r='22004' and r2='22004', r||' '||r2);

  -- A14 nobody but the service role can call it: not the coach (it would be a restore), not the client, not anon
  r  := pg_temp.as_user(K, format('select public.activate_paid_relationship(%L,%L,%L)', c, K, post));
  r2 := pg_temp.as_user(c, format('select public.activate_paid_relationship(%L,%L,%L)', c, K, post));
  insert into res values ('A14 the coach cannot call it to restore a client-ended relationship (42501)', r='42501' and pg_temp.row(c,K)=before, r);
  insert into res values ('A15 a signed-in client cannot call it either (42501)', r2='42501' and pg_temp.row(c,K)=before, r2);
  -- review H P3-1: the dangerous coach call is for a NEW pair (no 203 transition to refuse it), so
  -- only the EXECUTE grant stands between a coach and an active relationship with anyone
  r := pg_temp.as_user(K, format('select public.activate_paid_relationship(%L,%L,%L)', '2c400000-0000-0000-0000-000000000013', K, post));
  insert into res values ('A14b a coach cannot call it to create an active relationship with a new client (42501, no row)',
    r='42501' and pg_temp.row('2c400000-0000-0000-0000-000000000013', K)='none', r);
  r := pg_temp.as_anon(format('select public.activate_paid_relationship(%L,%L,%L)', c, K, post));
  insert into res values ('A16 anon cannot call it (42501)', r='42501' and pg_temp.row(c,K)=before, r);

  -- A17 only this pair is touched
  select count(*) into n from public.coach_client_relationships where coach_id=K and status='active';
  r := pg_temp.svc('2c400000-0000-0000-0000-000000000011', K, pre);
  insert into res values ('A17 an activation touches only its own pair',
    (select count(*) from public.coach_client_relationships where coach_id=K and status='active') = n+1
    and pg_temp.row(c,K)=before, r);

  -- A19 an ACTIVE row still carrying an old end time (a client restore made before 203, which did not
  -- clear it): only a CANCELLED row's end can refuse a purchase, so this activates and says so
  c := '2c400000-0000-0000-0000-000000000012';
  perform pg_temp.seed(c, K, 'active', now(), 'client', 'other');
  r := pg_temp.svc(c, K, pre);
  insert into res values ('A19 an active row with a stale pre-203 end time: the purchase is reported activated, not "left"',
    r='activated' and pg_temp.row(c,K) like 'active %', r||' '||pg_temp.row(c,K));

  -- A21 review A, A-1: a coach buying its own package (create-checkout binds the buyer to the caller and
  -- the coach to the package owner; nothing refuses caller = owner) never gets a relationship with itself
  r := pg_temp.svc(K, K, now());
  insert into res values ('A21 a self-purchase (client = coach) creates no relationship and is reported left',
    r like 'left:%' and not exists (select 1 from public.coach_client_relationships where client_id=K and coach_id=K), r);
end $$;

-- A18 posture: SECURITY DEFINER with a pinned search_path; EXECUTE for service_role only
insert into res
select 'A18 definer, search_path pinned, EXECUTE granted to service_role only',
       p.prosecdef and coalesce(array_to_string(p.proconfig,','),'') like '%search_path=%'
       and has_function_privilege('service_role', p.oid, 'EXECUTE')
       and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
       and not has_function_privilege('anon', p.oid, 'EXECUTE'),
       'secdef='||p.prosecdef||' config='||coalesce(array_to_string(p.proconfig,','),'none')
  from pg_proc p where p.oid = to_regprocedure('public.activate_paid_relationship(uuid,uuid,timestamptz)');
-- A20 review H P3-4: the webhook calls by NAMED arguments; a renamed parameter would 500 every checkout
insert into res
select 'A20 the parameter names the webhook sends (p_client, p_coach, p_purchased_at)',
       p.proargnames = array['p_client','p_coach','p_purchased_at'], coalesce(array_to_string(p.proargnames,','),'none')
  from pg_proc p where p.oid = to_regprocedure('public.activate_paid_relationship(uuid,uuid,timestamptz)');
insert into res select 'A20 the parameter names the webhook sends (p_client, p_coach, p_purchased_at)', false, 'function missing'
 where to_regprocedure('public.activate_paid_relationship(uuid,uuid,timestamptz)') is null;
insert into res select 'A18 definer, search_path pinned, EXECUTE granted to service_role only', false, 'function missing'
 where to_regprocedure('public.activate_paid_relationship(uuid,uuid,timestamptz)') is null;

select case when ok then 'PASS' else 'FAIL' end||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
