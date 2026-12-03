-- Migration 220 regression (architecture review R3-5: audit coverage of security lifecycle tables).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
-- Each A-row performs one write and counts the audit_events rows it produced, by action. The
-- existing 151/213/147 emitters are checked to fire exactly once (never twice) and the B2
-- "incidental change emits nothing" rule is kept by negative controls.
-- On 000-219 the new-coverage rows FAIL (the reproduction); on 000-220 every row PASSes.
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

-- audit rows with this action written since the marker id sequence point (counted by recorded_at
-- ordering is unsafe inside one transaction: now() is constant), so count by action and diff.
create function pg_temp.n(a text) returns int language sql as $$
  select count(*)::int from public.audit_events where action = a $$;

-- Fixtures (service path) --------------------------------------------------------------------
--   K coach   C client   A admin   M member   X exercise-owner coach
insert into auth.users(id,email) values
  ('a2200000-0000-0000-0000-0000000000c1','au-coach@local'),
  ('a2200000-0000-0000-0000-0000000000b1','au-client@local'),
  ('a2200000-0000-0000-0000-0000000000ad','au-admin@local'),
  ('a2200000-0000-0000-0000-0000000000a1','au-member@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach'  where id='a2200000-0000-0000-0000-0000000000c1';
update public.user_profiles set role='client' where id in ('a2200000-0000-0000-0000-0000000000b1','a2200000-0000-0000-0000-0000000000a1');
update public.user_profiles set role='admin'  where id='a2200000-0000-0000-0000-0000000000ad';
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status) values ('a2200000-0000-0000-0000-0000000000c1','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;

do $$
declare
  K constant uuid := 'a2200000-0000-0000-0000-0000000000c1';
  C constant uuid := 'a2200000-0000-0000-0000-0000000000b1';
  A constant uuid := 'a2200000-0000-0000-0000-0000000000ad';
  M constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  r text; n0 int; n1 int; n2 int; d jsonb; ps uuid; prov text; sid uuid; pid uuid; eid uuid;
begin
  -- ── relationships ────────────────────────────────────────────────────────────────────────
  n0 := pg_temp.n('coach_client_relationships.insert');
  insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values (K,C,'active','coach');
  n1 := pg_temp.n('coach_client_relationships.insert');
  select delta, subject_pseudonym, actor_provenance into d, ps, prov from public.audit_events
   where action='coach_client_relationships.insert' order by recorded_at desc, id limit 1;
  insert into res values ('A01 a relationship inserted active (service path) is audited',
    n1 = n0 + 1 and d->'after'->>'status' = 'active' and prov = 'system', 'n='||(n1-n0)||' delta='||coalesce(d::text,'-')||' prov='||coalesce(prov,'-'));
  insert into res values ('A02 the relationship audit subject is a pseudonym, never the client id',
    ps is not null and ps <> C and ps = (select pseudonym from public.audit_identity_map where subject_id = C), coalesce(ps::text,'null'));

  n0 := pg_temp.n('coach_client_relationships.insert');
  r := pg_temp.run_as(M, format($q$insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values (%L,%L,'pending','client')$q$, K, M));
  n1 := pg_temp.n('coach_client_relationships.insert');
  select actor_provenance into prov from public.audit_events where action='coach_client_relationships.insert' and actor_id = M limit 1;
  insert into res values ('A03 a member''s own relationship request (the app''s insert) is audited, grounded',
    r = 'ok/n=1' and n1 = n0 + 1 and prov = 'grounded', r||' n='||(n1-n0)||' prov='||coalesce(prov,'-'));

  n0 := pg_temp.n('coach_client_relationships.status');
  update public.coach_client_relationships set status='cancelled' where coach_id=K and client_id=M;
  n1 := pg_temp.n('coach_client_relationships.status');
  insert into res values ('A04 a status UPDATE is still audited exactly once (151/213, no double audit)', n1 = n0 + 1, 'n='||(n1-n0));

  n0 := (select count(*) from public.audit_events where action like 'coach_client_relationships.%');
  update public.coach_client_relationships set request_message='note only' where coach_id=K and client_id=M;
  n1 := (select count(*) from public.audit_events where action like 'coach_client_relationships.%');
  insert into res values ('A05 an incidental relationship change emits nothing (B2 negative control)', n1 = n0, 'n='||(n1-n0));

  n0 := pg_temp.n('coach_client_relationships.delete');
  delete from public.coach_client_relationships where coach_id=K and client_id=M;
  n1 := pg_temp.n('coach_client_relationships.delete');
  select delta into d from public.audit_events where action='coach_client_relationships.delete' limit 1;
  insert into res values ('A06 a relationship DELETE is audited with its last status',
    n1 = n0 + 1 and d->'before'->>'status' = 'cancelled' and d->'after' = 'null'::jsonb, 'n='||(n1-n0)||' delta='||coalesce(d::text,'-'));

  -- ── subscriptions ────────────────────────────────────────────────────────────────────────
  n0 := pg_temp.n('subscriptions.insert');
  insert into public.subscriptions(user_id,kind,status,stripe_subscription_id,plan_tier)
    values (C,'ai_guided','active','sub_a220_1','pro') returning id into sid;
  n1 := pg_temp.n('subscriptions.insert');
  select delta into d from public.audit_events where action='subscriptions.insert' limit 1;
  insert into res values ('A07 a subscription inserted ACTIVE (an entitlement grant) is audited',
    n1 = n0 + 1 and d->'after'->>'status' = 'active' and d->'after'->>'kind' = 'ai_guided', 'n='||(n1-n0)||' delta='||coalesce(d::text,'-'));

  n0 := pg_temp.n('subscriptions.insert');
  insert into public.subscriptions(user_id,kind,status,stripe_subscription_id) values (M,'self_guided','incomplete','sub_a220_2');
  n1 := pg_temp.n('subscriptions.insert');
  insert into res values ('A08 a non-entitling (incomplete) subscription insert emits nothing (negative control)', n1 = n0, 'n='||(n1-n0));

  n0 := pg_temp.n('subscriptions.entitlement');
  update public.subscriptions set status='canceled' where id=sid;
  n1 := pg_temp.n('subscriptions.entitlement');
  insert into res values ('A09 a subscription status UPDATE is audited exactly once (151, no double audit)', n1 = n0 + 1, 'n='||(n1-n0));

  n0 := pg_temp.n('subscriptions.delete');
  delete from public.subscriptions where id=sid;
  n1 := pg_temp.n('subscriptions.delete');
  insert into res values ('A10 a subscription DELETE is audited', n1 = n0 + 1, 'n='||(n1-n0));

  -- ── payments ─────────────────────────────────────────────────────────────────────────────
  n0 := pg_temp.n('payments.status');
  insert into public.payments(user_id,kind,amount_cents,status) values (C,'coach_package',5000,'pending') returning id into pid;
  n1 := pg_temp.n('payments.status');
  insert into res values ('A11 checkout''s pending payment row emits nothing (negative control)', n1 = n0, 'n='||(n1-n0));
  update public.payments set status='paid' where id=pid;
  n2 := pg_temp.n('payments.status');
  select delta, category into d, r from public.audit_events where action='payments.status' limit 1;
  insert into res values ('A12 a payment pending -> paid is audited as financial',
    n2 = n1 + 1 and r = 'financial' and d->'before'->>'status' = 'pending' and d->'after'->>'status' = 'paid', 'n='||(n2-n1)||' '||coalesce(r,'-')||' '||coalesce(d::text,'-'));
  n0 := pg_temp.n('payments.status');
  update public.payments set stripe_payment_intent_id='pi_a220' where id=pid;
  n1 := pg_temp.n('payments.status');
  insert into res values ('A13 a non-status payment update emits nothing (negative control)', n1 = n0, 'n='||(n1-n0));
  n0 := pg_temp.n('payments.status');
  insert into public.payments(user_id,kind,amount_cents,status) values (C,'event_ticket',1000,'paid');
  n1 := pg_temp.n('payments.status');
  insert into res values ('A14 a payment born paid (no pending step) is audited', n1 = n0 + 1, 'n='||(n1-n0));
  n0 := pg_temp.n('payments.delete');
  delete from public.payments where id=pid;
  n1 := pg_temp.n('payments.delete');
  insert into res values ('A15 a payment DELETE is audited', n1 = n0 + 1, 'n='||(n1-n0));

  -- ── admin_role_assignments (the admin's own write path, RLS on) ─────────────────────────
  n0 := pg_temp.n('admin_role_assignments.insert');
  r := pg_temp.run_as(A, format($q$insert into public.admin_role_assignments(user_id,admin_role,granted_by) values (%L,'support',%L)$q$, M, A));
  n1 := pg_temp.n('admin_role_assignments.insert');
  select delta, actor_provenance into d, prov from public.audit_events where action='admin_role_assignments.insert' limit 1;
  insert into res values ('A16 granting an admin role is audited (admin_action, grounded, role in delta)',
    r = 'ok/n=1' and n1 = n0 + 1 and d->'after'->>'admin_role' = 'support' and prov = 'grounded', r||' n='||(n1-n0)||' '||coalesce(d::text,'-'));
  n0 := pg_temp.n('admin_role_assignments.update');
  r := pg_temp.run_as(A, format($q$update public.admin_role_assignments set admin_role='trust_lead' where user_id=%L$q$, M));
  n1 := pg_temp.n('admin_role_assignments.update');
  insert into res values ('A17 changing an admin role is audited', r = 'ok/n=1' and n1 = n0 + 1, r||' n='||(n1-n0));
  n0 := pg_temp.n('admin_role_assignments.delete');
  r := pg_temp.run_as(A, format($q$delete from public.admin_role_assignments where user_id=%L$q$, M));
  n1 := pg_temp.n('admin_role_assignments.delete');
  insert into res values ('A18 revoking an admin role is audited', r = 'ok/n=1' and n1 = n0 + 1, r||' n='||(n1-n0));

  -- ── platform_settings (the commission rate) ──────────────────────────────────────────────
  n0 := pg_temp.n('platform_settings.update');
  r := pg_temp.run_as(A, $q$update public.platform_settings set value='0.15' where key='marketplace_commission_rate'$q$);
  n1 := pg_temp.n('platform_settings.update');
  select delta into d from public.audit_events where action='platform_settings.update' limit 1;
  insert into res values ('A19 changing the marketplace commission rate is audited with before/after',
    r = 'ok/n=1' and n1 = n0 + 1 and d->'after'->>'value' = '0.15' and d->'before'->>'key' = 'marketplace_commission_rate', r||' n='||(n1-n0)||' '||coalesce(d::text,'-'));
  n0 := pg_temp.n('platform_settings.update');
  r := pg_temp.run_as(A, $q$update public.platform_settings set updated_at=now() where key='marketplace_commission_rate'$q$);
  n1 := pg_temp.n('platform_settings.update');
  insert into res values ('A20 a no-value-change settings write emits nothing (negative control)', r = 'ok/n=1' and n1 = n0, r||' n='||(n1-n0));

  -- ── custom_exercises publication ─────────────────────────────────────────────────────────
  n0 := pg_temp.n('custom_exercises.publication');
  eid := 'a2200000-0000-0000-0000-0000000e0001';
  r := pg_temp.run_as(K, format($q$insert into public.custom_exercises(id,coach_id,name,visibility) values (%L,%L,'A220 private draft','private')$q$, eid, K));
  n1 := pg_temp.n('custom_exercises.publication');
  insert into res values ('A21 a coach''s private draft emits nothing (negative control)', r = 'ok/n=1' and n1 = n0, r||' n='||(n1-n0));
  r := pg_temp.run_as(K, format($q$update public.custom_exercises set submission_status='pending', submitted_at=now() where id=%L$q$, eid));
  n2 := pg_temp.n('custom_exercises.publication');
  insert into res values ('A22 a coach submitting their own private draft emits nothing (negative control)', r = 'ok/n=1' and n2 = n1, r||' n='||(n2-n1));
  r := pg_temp.run_as(A, format($q$update public.custom_exercises set submission_status='approved', visibility='global', approved_at=now() where id=%L$q$, eid));
  n1 := pg_temp.n('custom_exercises.publication');
  select delta, subject_pseudonym into d, ps from public.audit_events where action='custom_exercises.publication' limit 1;
  insert into res values ('A23 an admin approving and publishing an exercise is audited (subject = owner pseudonym)',
    r = 'ok/n=1' and n1 = n2 + 1 and d->'after'->>'visibility' = 'global' and d->'before'->>'submission_status' = 'pending'
      and ps = (select pseudonym from public.audit_identity_map where subject_id = K), r||' n='||(n1-n2)||' '||coalesce(d::text,'-'));
  r := pg_temp.run_as(A, format($q$update public.custom_exercises set submission_status='rejected', visibility='private' where id=%L$q$, eid));
  n2 := pg_temp.n('custom_exercises.publication');
  insert into res values ('A24 unpublishing an exercise is audited', r = 'ok/n=1' and n2 = n1 + 1, r||' n='||(n2-n1));
  r := pg_temp.run_as(K, format($q$update public.custom_exercises set description='just words' where id=%L$q$, eid));
  n1 := pg_temp.n('custom_exercises.publication');
  insert into res values ('A25 a non-publication edit emits nothing (negative control)', r = 'ok/n=1' and n1 = n2, r||' n='||(n1-n2));
  insert into public.custom_exercises(coach_id,name,visibility,submission_status) values (K,'A220 born global','global','approved');
  n2 := pg_temp.n('custom_exercises.publication');
  insert into res values ('A26 an exercise inserted already public is audited', n2 = n1 + 1, 'n='||(n2-n1));
  r := pg_temp.run_as(K, $q$update public.custom_exercises set visibility='private', submission_status=null where name='A220 born global'$q$);
  n1 := pg_temp.n('custom_exercises.publication');
  insert into res values ('A26b a coach withdrawing their own public exercise is audited (old state public)', r = 'ok/n=1' and n1 = n2 + 1, r||' n='||(n1-n2));

  -- ── user_profiles.role ───────────────────────────────────────────────────────────────────
  n0 := pg_temp.n('user_profiles.role.set');
  r := pg_temp.run_as(A, format($q$select public.admin_set_user_role(%L,'coach')$q$, M));
  n1 := pg_temp.n('user_profiles.role.set');
  insert into res values ('A27 admin_set_user_role is audited exactly once (its own row; trigger skips it)',
    r = 'ok/n=1' and n1 = n0 + 1, r||' n='||(n1-n0));
  update public.user_profiles set role='admin' where id=M;
  n2 := pg_temp.n('user_profiles.role.set');
  select delta, actor_provenance into d, prov from public.audit_events where action='user_profiles.role.set' and delta->'after'->>'role'='admin'
     and subject_pseudonym = (select pseudonym from public.audit_identity_map where subject_id = M) limit 1;
  insert into res values ('A28 a role change on the service path (SQL editor / service_role) is audited',
    n2 = n1 + 1 and d->'before'->>'role' = 'coach' and prov = 'system', 'n='||(n2-n1)||' '||coalesce(d::text,'-'));
  update public.user_profiles set first_name='Renamed' where id=M;
  n1 := pg_temp.n('user_profiles.role.set');
  insert into res values ('A29 a non-role profile update emits nothing (negative control)', n1 = n2, 'n='||(n1-n2));
  r := pg_temp.run_as(C, format($q$update public.user_profiles set role='admin' where id=%L$q$, C));
  n2 := pg_temp.n('user_profiles.role.set');
  insert into res values ('A30 a client still cannot set its own role (115 unchanged), and nothing is audited',
    r like '42501%' and n2 = n1 and (select role from public.user_profiles where id=C) = 'client', r||' n='||(n2-n1));
end $$;

-- Any audit row written by the new triggers must stay within A6: no phi_correction, no PHI
-- columns in a delta (only the lifecycle keys named in the migration).
insert into res
select 'A31 every new-trigger delta carries only lifecycle keys (no PHI)',
       coalesce(bool_and(k in ('status','plan_tier','kind','admin_role','key','value','visibility','submission_status',
                               'content_status','approved_at','role')), false),
       coalesce(string_agg(distinct k, ','), 'none')
  from public.audit_events e,
       lateral (select jsonb_object_keys(coalesce(nullif(e.delta->'before','null'::jsonb),'{}'::jsonb)) k
                union select jsonb_object_keys(coalesce(nullif(e.delta->'after','null'::jsonb),'{}'::jsonb))) ks
 where e.action in ('coach_client_relationships.insert','coach_client_relationships.delete','subscriptions.insert',
                    'subscriptions.delete','payments.status','payments.delete','admin_role_assignments.insert',
                    'admin_role_assignments.update','admin_role_assignments.delete','platform_settings.update',
                    'custom_exercises.publication','user_profiles.role.set');

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
