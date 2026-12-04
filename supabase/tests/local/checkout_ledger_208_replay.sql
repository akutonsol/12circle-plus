-- Migration 208 regression harness: the Stripe checkout ledger (public.stripe_checkout_ledger and
-- its only writer public.record_checkout_outcome). LOOPBACK replay only; one transaction, always
-- ROLLED BACK. Output: PASS|id|detail / FAIL|id|detail.
-- On 000-207 every L row FAILs (the ledger does not exist); on 000-208 every row PASSes.
-- The webhook half (which event records which state, ordering, retries) is
-- supabase/tests/functions/checkout_fulfilment.test.mjs. Two-session races are in the .sh.
\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to anon, authenticated, service_role;
create temp table expected(id text);
insert into expected values ('L01'),('L02'),('L03'),('L04'),('L05'),('L06'),('L07'),('L08'),('L09'),('L10'),
  ('L11'),('L12'),('L13'),('L14'),('L15'),('L16'),('L17'),('L18'),('L19'),('L20'),('L27'),
  ('L28'),('L29'),('L30'),('L31');

-- the webhook's call, as PostgREST makes it for the service-role key (no sub claim)
create function pg_temp.rec(s text, st text, ev text, ev_type text, c uuid, k uuid, p uuid,
                            ps text default 'paid', rel text default null, ex text default null) returns text
language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  set local role service_role;
  begin
    r := public.record_checkout_outcome(s, st, ev, ev_type, 'package', c, k, p, 12000::bigint, 'usd', ps, rel, ex);
  exception when others then r := sqlstate;
  end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.as_role(rl text, u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims',
    case when u is null then json_build_object('role', rl)::text else json_build_object('sub', u, 'role', rl)::text end, true);
  execute format('set local role %I', rl);
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.led(s text) returns text language plpgsql as $$
declare r text;
begin
  if to_regclass('public.stripe_checkout_ledger') is null then return 'no-ledger'; end if;
  execute format($q$select coalesce((select state||' rel='||coalesce(relationship_outcome,'null')||' review='||needs_review
                  ||' ps='||coalesce(payment_status,'null')||' first='||first_event_id||' last='||last_event_id
                  ||' ex='||coalesce(exception,'null') from public.stripe_checkout_ledger where checkout_session_id=%L),'none')$q$, s)
    into r;
  return r;
end $$;

insert into auth.users(id,email,email_confirmed_at)
select ('2c500000-0000-0000-0000-0000000000'||lpad(n::text,2,'0'))::uuid, 'l205-'||n||'@local', now()
  from generate_series(1,6) n
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id = '2c500000-0000-0000-0000-000000000001';
insert into public.payments(id, user_id, kind, coach_id, amount_cents, currency, status, sessions)
values ('2c5000aa-0000-0000-0000-000000000001', '2c500000-0000-0000-0000-000000000002', 'package',
        '2c500000-0000-0000-0000-000000000001', 12000, 'usd', 'pending', 5);

do $$
declare
  K constant uuid := '2c500000-0000-0000-0000-000000000001';
  C constant uuid := '2c500000-0000-0000-0000-000000000002';
  C2 constant uuid := '2c500000-0000-0000-0000-000000000003';
  P constant uuid := '2c5000aa-0000-0000-0000-000000000001';
  r text; r2 text; before text; n int;
begin
  if to_regclass('public.stripe_checkout_ledger') is null then return; end if;

  -- L01 a paid completion: one row, fulfilled, with the Stripe ids, parties and amount
  r := pg_temp.rec('cs_L01', 'fulfilled', 'evt_L01', 'checkout.session.completed', C, K, P, 'paid', 'activated');
  insert into res select 'L01 a first terminal outcome is recorded with ids, parties, amount', r='fulfilled'
    and exists (select 1 from public.stripe_checkout_ledger where checkout_session_id='cs_L01' and user_id=C and coach_id=K
                and payment_id=P and amount_total=12000 and currency='usd' and kind='package' and not needs_review
                and first_event_id='evt_L01' and first_event_type='checkout.session.completed'), r||' '||pg_temp.led('cs_L01');

  -- L02 the same event again (redelivery): nothing changes
  before := pg_temp.led('cs_L01');
  r := pg_temp.rec('cs_L01', 'fulfilled', 'evt_L01', 'checkout.session.completed', C, K, P, 'paid', 'activated');
  insert into res values ('L02 a redelivered terminal outcome changes nothing', r='unchanged: fulfilled' and pg_temp.led('cs_L01')=before, r);

  -- L03 W2-PAY: completed unpaid -> awaiting; async success -> fulfilled; first event kept, last updated
  r := pg_temp.rec('cs_L03', 'awaiting_payment', 'evt_L03a', 'checkout.session.completed', C, K, P, 'unpaid');
  r2 := pg_temp.rec('cs_L03', 'fulfilled', 'evt_L03b', 'checkout.session.async_payment_succeeded', C, K, P, 'paid', 'activated');
  insert into res values ('L03 awaiting_payment then async success: fulfilled, first event kept, last event and payment_status updated',
    r='awaiting_payment' and r2='fulfilled'
    and pg_temp.led('cs_L03')='fulfilled rel=activated review=false ps=paid first=evt_L03a last=evt_L03b ex=null', r||' '||r2||' '||pg_temp.led('cs_L03'));

  -- L04 a repeated awaiting (duplicate unpaid completion) is a no-op
  r := pg_temp.rec('cs_L04', 'awaiting_payment', 'evt_L04', 'checkout.session.completed', C, K, P, 'unpaid');
  r2 := pg_temp.rec('cs_L04', 'awaiting_payment', 'evt_L04', 'checkout.session.completed', C, K, P, 'unpaid');
  insert into res values ('L04 a repeated awaiting_payment is a no-op', r2='unchanged: awaiting_payment', r||' '||r2);

  -- L05 Stripe does not order deliveries: the async success first, the unpaid completion late
  r := pg_temp.rec('cs_L05', 'fulfilled', 'evt_L05b', 'checkout.session.async_payment_succeeded', C, K, P, 'paid', 'activated');
  r2 := pg_temp.rec('cs_L05', 'awaiting_payment', 'evt_L05a', 'checkout.session.completed', C, K, P, 'unpaid');
  insert into res values ('L05 a late unpaid completion cannot demote a fulfilled session',
    r2='unchanged: fulfilled' and pg_temp.led('cs_L05') like 'fulfilled % ps=paid first=evt_L05b last=evt_L05b %', r2||' '||pg_temp.led('cs_L05'));

  -- L06 awaiting -> payment_failed
  r := pg_temp.rec('cs_L06', 'awaiting_payment', 'evt_L06a', 'checkout.session.completed', C, K, P, 'unpaid');
  r2 := pg_temp.rec('cs_L06', 'payment_failed', 'evt_L06b', 'checkout.session.async_payment_failed', C, K, P, 'unpaid');
  insert into res values ('L06 awaiting_payment then async failure: payment_failed, not for review', r2='payment_failed'
    and pg_temp.led('cs_L06') like 'payment_failed rel=null review=false %', r2||' '||pg_temp.led('cs_L06'));

  -- L07 a contradicting terminal outcome: the state stands, the contradiction is flagged once
  r := pg_temp.rec('cs_L06', 'fulfilled', 'evt_L07', 'checkout.session.async_payment_succeeded', C, K, P, 'paid');
  before := pg_temp.led('cs_L06');
  r2 := pg_temp.rec('cs_L06', 'fulfilled', 'evt_L07', 'checkout.session.async_payment_succeeded', C, K, P, 'paid');
  insert into res values ('L07 success after a recorded failure: state stays payment_failed, needs_review, recorded once',
    r='contradicted: payment_failed' and before like 'payment_failed rel=null review=true %contradicting fulfilled from checkout.session.async_payment_succeeded evt_L07 after payment_failed'
    and r2='unchanged: payment_failed' and pg_temp.led('cs_L06')=before, r||' / '||r2||' / '||before);

  -- L08 the P2-3 case: paid, 204 left it -> fulfilled AND needs_review with the reason
  r := pg_temp.rec('cs_L08', 'fulfilled', 'evt_L08', 'checkout.session.completed', C, K, P, 'paid',
                   'left: purchase predates the cancellation',
                   'paid, but the coaching relationship was not activated (left: purchase predates the cancellation)');
  insert into res values ('L08 a paid purchase that was not fully granted is needs_review with its reason', r='fulfilled'
    and pg_temp.led('cs_L08') like 'fulfilled rel=left: purchase predates the cancellation review=true %ex=paid, but the coaching relationship was not activated%',
    pg_temp.led('cs_L08'));

  -- L09 an exception noted while waiting survives a terminal outcome that carries none
  r := pg_temp.rec('cs_L09', 'awaiting_payment', 'evt_L09a', 'checkout.session.completed', C, K, P, 'weird', null, 'unrecognised payment_status');
  r2 := pg_temp.rec('cs_L09', 'payment_failed', 'evt_L09b', 'checkout.session.async_payment_failed', C, K, P, 'unpaid');
  insert into res values ('L09 an exception recorded while waiting is kept on the terminal row',
    r2='payment_failed' and pg_temp.led('cs_L09') like '% review=true % ex=unrecognised payment_status', pg_temp.led('cs_L09'));

  -- L10 required arguments and the state vocabulary
  r := pg_temp.rec(null, 'fulfilled', 'evt', 'checkout.session.completed', C, K, P);
  r2 := pg_temp.rec('cs_L10', 'fulfilled', '', 'checkout.session.completed', C, K, P);
  insert into res values ('L10 a missing session or event id is refused (22004); an unknown state (22023); nothing written',
    r='22004' and r2='22004' and pg_temp.rec('cs_L10', 'refunded', 'evt', 'x', C, K, P)='22023'
    and pg_temp.rec('', 'fulfilled', 'evt', 'x', C, K, P)='22004'
    and pg_temp.led('cs_L10')='none', r||' '||r2);

  -- L11/L12 nobody signed in can see or write the ledger, or call its writer
  r := pg_temp.as_role('authenticated', C, 'select count(*) from public.stripe_checkout_ledger');
  r2 := pg_temp.as_role('anon', null, 'select count(*) from public.stripe_checkout_ledger');
  insert into res values ('L11 a signed-in client (even the one the row is about) and anon cannot read the ledger (42501)',
    r='42501' and r2='42501', r||' '||r2);
  r := pg_temp.as_role('authenticated', C, format($q$select public.record_checkout_outcome('cs_L12','fulfilled','evt_x','checkout.session.completed','package',%L,%L,null,1,'usd','paid',null,null)$q$, C, K));
  r2 := pg_temp.as_role('anon', null, $q$select public.record_checkout_outcome('cs_L12','fulfilled','evt_x','checkout.session.completed','package',null,null,null,1,'usd','paid',null,null)$q$);
  insert into res values ('L12 a signed-in user and anon cannot call record_checkout_outcome (42501), nothing written',
    r='42501' and r2='42501' and pg_temp.led('cs_L12')='none', r||' '||r2);
  r := pg_temp.as_role('authenticated', K, $q$insert into public.stripe_checkout_ledger(checkout_session_id,state,first_event_id,first_event_type,last_event_id,last_event_type) values ('cs_L13','fulfilled','e','t','e','t')$q$);
  insert into res values ('L13 a coach cannot insert a ledger row directly (42501)', r='42501' and pg_temp.led('cs_L13')='none', r);

  -- L14 the service role reads, but cannot bypass the state machine with a direct write
  r := pg_temp.as_role('service_role', null, 'select count(*) from public.stripe_checkout_ledger');
  r2 := pg_temp.as_role('service_role', null, $q$update public.stripe_checkout_ledger set state='fulfilled' where checkout_session_id='cs_L06'$q$);
  insert into res values ('L14 service_role may SELECT; a direct UPDATE/INSERT/DELETE is refused (42501)',
    r like 'ok:%' and r2='42501'
    and pg_temp.as_role('service_role', null, $q$delete from public.stripe_checkout_ledger$q$)='42501'
    and pg_temp.as_role('service_role', null, $q$insert into public.stripe_checkout_ledger(checkout_session_id,state,first_event_id,first_event_type,last_event_id,last_event_type) values ('cs_L14','fulfilled','e','t','e','t')$q$)='42501'
    and pg_temp.led('cs_L06') like 'payment_failed %', r||' '||r2);

  -- L15 the record of money taken outlives the account (FK SET NULL), keyed by the Stripe session
  r := pg_temp.rec('cs_L15', 'fulfilled', 'evt_L15', 'checkout.session.completed', C2, K, null);
  delete from auth.users where id = C2;
  insert into res select 'L15 deleting the client keeps the ledger row (user_id set null)', r='fulfilled'
    and exists (select 1 from public.stripe_checkout_ledger where checkout_session_id='cs_L15' and user_id is null and coach_id=K),
    pg_temp.led('cs_L15');

  -- L16 needs_review is derived from exception, so it cannot be cleared without the reason
  insert into res select 'L16 needs_review is generated from exception (cannot be set independently)',
    (select attgenerated = 's' from pg_attribute where attrelid='public.stripe_checkout_ledger'::regclass and attname='needs_review'), 'generated';

  -- L27 (integration review 5, F5) a purchaser whose profile is gone: the outcome is still recorded
  -- (no FK error, so no endless 500/retry), with the unknown id nulled and named for review
  r := pg_temp.rec('cs_L27', 'fulfilled', 'evt_L27', 'checkout.session.completed',
                   '2c5000ff-0000-0000-0000-0000000000ff'::uuid, K, null, 'paid', null);
  insert into res select 'L27 an outcome for a purchaser with no profile is recorded, flagged for review',
    r='fulfilled' and exists (select 1 from public.stripe_checkout_ledger where checkout_session_id='cs_L27'
      and user_id is null and needs_review and exception like '%purchaser 2c5000ff-0000-0000-0000-0000000000ff has no profile%'),
    r||' '||pg_temp.led('cs_L27');

  -- Phase 5 (independent review R2: mutants L4, L6, L12, L14 survived 27/27)
  -- L28/L31 a contradicting terminal event names other parties and another relationship outcome:
  -- the recorded purchase keeps its own (only the contradiction is appended)
  r := pg_temp.rec('cs_L28', 'fulfilled', 'evt_L28a', 'checkout.session.completed', C, K, P, 'paid', 'activated');
  r2 := public.record_checkout_outcome('cs_L28', 'payment_failed', 'evt_L28b', 'checkout.session.async_payment_failed', 'coach',
          '2c500000-0000-0000-0000-000000000004'::uuid, '2c500000-0000-0000-0000-000000000005'::uuid, null, 1::bigint, 'eur', 'unpaid',
          'left: something else', null);
  insert into res select 'L28 a contradicting event does not overwrite the parties, kind, amount or payment of the recorded purchase',
    r='fulfilled' and r2='contradicted: fulfilled' and exists (select 1 from public.stripe_checkout_ledger where checkout_session_id='cs_L28'
      and user_id=C and coach_id=K and payment_id=P and kind='package' and amount_total=12000 and currency='usd' and payment_status='paid'
      and needs_review and last_event_id='evt_L28b'),
    r||' '||r2||' '||pg_temp.led('cs_L28');
  insert into res select 'L31 a contradicting event does not overwrite the recorded relationship outcome',
    (select relationship_outcome='activated' from public.stripe_checkout_ledger where checkout_session_id='cs_L28'), pg_temp.led('cs_L28');
  -- L29 a payment id with no payments row: recorded (no FK error, so no endless 500/retry), nulled, named for review
  r := pg_temp.rec('cs_L29', 'fulfilled', 'evt_L29', 'checkout.session.completed', C, K, '2c5000aa-0000-0000-0000-0000000000ff'::uuid, 'paid', null);
  insert into res select 'L29 an outcome naming an unknown payment is recorded, the id nulled and named for review',
    r='fulfilled' and exists (select 1 from public.stripe_checkout_ledger where checkout_session_id='cs_L29' and payment_id is null
      and user_id=C and needs_review and exception like '%payment 2c5000aa-0000-0000-0000-0000000000ff not found%'),
    r||' '||pg_temp.led('cs_L29');
  -- L30 a coach with no profile: recorded, nulled, flagged
  r := pg_temp.rec('cs_L30', 'fulfilled', 'evt_L30', 'checkout.session.completed', C, '2c5000ff-0000-0000-0000-0000000000fe'::uuid, null, 'paid', null);
  insert into res select 'L30 an outcome naming a coach with no profile is recorded, the id nulled and named for review',
    r='fulfilled' and exists (select 1 from public.stripe_checkout_ledger where checkout_session_id='cs_L30' and coach_id is null
      and user_id=C and needs_review and exception like '%coach 2c5000ff-0000-0000-0000-0000000000fe has no profile%'),
    r||' '||pg_temp.led('cs_L30');
end $$;

-- L17 posture: SECURITY DEFINER, pinned search_path, EXECUTE for service_role only
insert into res
select 'L17 definer, search_path pinned, EXECUTE granted to service_role only',
       p.prosecdef and coalesce(array_to_string(p.proconfig,','),'') like '%search_path=%'
       and has_function_privilege('service_role', p.oid, 'EXECUTE')
       and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
       and not has_function_privilege('anon', p.oid, 'EXECUTE'),
       'secdef='||p.prosecdef||' config='||coalesce(array_to_string(p.proconfig,','),'none')
  from pg_proc p where p.oid = to_regprocedure('public.record_checkout_outcome(text,text,text,text,text,uuid,uuid,uuid,bigint,text,text,text,text)');
-- L18 the webhook calls by NAMED arguments; a renamed parameter would 500 every checkout event
insert into res
select 'L18 the parameter names the webhook sends',
       p.proargnames = array['p_session','p_state','p_event_id','p_event_type','p_kind','p_user','p_coach','p_payment',
                             'p_amount_total','p_currency','p_payment_status','p_relationship_outcome','p_exception'],
       coalesce(array_to_string(p.proargnames,','),'none')
  from pg_proc p where p.oid = to_regprocedure('public.record_checkout_outcome(text,text,text,text,text,uuid,uuid,uuid,bigint,text,text,text,text)');
-- L19 RLS is on and there is no policy (only the definer function and service_role SELECT reach it)
insert into res
select 'L19 RLS enabled, no policy, no privilege for anon/authenticated',
       c.relrowsecurity and not exists (select 1 from pg_policy where polrelid=c.oid)
       and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
       and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
       and has_table_privilege('service_role', c.oid, 'SELECT')
       and not has_table_privilege('service_role', c.oid, 'INSERT,UPDATE,DELETE,TRUNCATE'),
       'rls='||c.relrowsecurity
  from pg_class c where c.oid = to_regclass('public.stripe_checkout_ledger');
-- L20 (verifies the EXISTING I-PAY-01 guarantee the webhook relies on) the credit grant exactly as
-- PostgREST sends the webhook's upsert, twice for one payment: one block, granted once
do $$
declare n int; t int;
begin
  if to_regclass('public.stripe_checkout_ledger') is null then return; end if;
  for i in 1..2 loop
    insert into public.client_session_credits(client_id, coach_id, payment_id, sessions_total)
    values ('2c500000-0000-0000-0000-000000000002','2c500000-0000-0000-0000-000000000001','2c5000aa-0000-0000-0000-000000000001', 5)
    on conflict (payment_id) do nothing;
  end loop;
  select count(*), sum(sessions_total) into n, t from public.client_session_credits where payment_id='2c5000aa-0000-0000-0000-000000000001';
  insert into res values ('L20 the webhook''s credit grant twice for one payment: one block of 5', n=1 and t=5, n||' rows, '||t||' sessions');
end $$;

insert into res select e.id||' (missing)', false, 'stripe_checkout_ledger / record_checkout_outcome do not exist (pre-208)'
  from expected e where not exists (select 1 from res where split_part(res.id,' ',1) = e.id);

select case when ok then 'PASS' else 'FAIL' end||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
