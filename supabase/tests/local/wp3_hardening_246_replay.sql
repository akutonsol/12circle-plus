-- Migration 246 regression (Phase 6 WP3 independent review, decision-free fixes). LOCAL REPLAY only
-- (loopback scratch DB). One transaction, always ROLLED BACK. Output: `PASS|id|detail` / `FAIL|id|detail`.
--
--   AU01-AU04  WP3-A1  audit_record_event is server-only; definer emitters still write
--   RC01-RC09  WP3-B3  a coach cannot manufacture has_coached() by cancelling a pending row;
--                      decline / end / client withdrawal still work (controls)
--   EX01-EX08  WP3-B2  a non-coach cannot put an exercise into global / approved; private still works,
--                      a coach's global exercise still goes live (today's app behaviour, OD-10/OD-32
--                      undecided), an admin approves and a content editor publishes (controls);
--                      INFO EX-R1 measures the residual: a coach-role signup still publishes
--   AC01-AC04  WP3-A4  admin_role_capabilities changes (insert, delete, update) are audited
--   PS01-PS05  WP3-A12 the commission rate is a number in [0, 1]
--   NK01       WP3-A15 pin: exercise_name_key keeps member EXECUTE (revoking it broke publishing)
--   MJ01-MJ03  RR-2 / RR4-1    the Edge .mjs RPC call sites are executable by their caller role, and only it
--   RN01-RN07  WP3-A9 / RR-1  a support-holding coach renames another member only through the audited
--                      RPC; the RPC's own checks and self-rename unchanged (controls)
-- On 000-245 the AU01/AU02, RC01-RC03, EX01/EX02/EX04, AC01/AC02 and RN01 rows FAIL (the defects); on
-- 000-246 every row PASSes.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

create function pg_temp.val_as(u uuid, expr text) returns text language plpgsql as $$
declare v text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute 'select (' || expr || ')::text' into v;
  exception when others then v := 'ERR ' || sqlstate; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return coalesce(v, 'null');
end $$;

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

create function pg_temp.ok(p_id text, p_ok boolean, p_detail text) returns void language sql as $$
  insert into res values (p_id, coalesce(p_ok, false), p_detail) $$;

create function pg_temp.audits(p_action text) returns int language sql as $$
  select count(*)::int from public.audit_events where action = p_action $$;

-- Fixtures ---------------------------------------------------------------------------------
insert into auth.users(id, email) values
  ('a2460000-0000-0000-0000-0000000000c1','w246-client@local'),     -- C:  active client of K
  ('a2460000-0000-0000-0000-0000000000c2','w246-client2@local'),    -- C2: no relationship with K
  ('a2460000-0000-0000-0000-0000000000c3','w246-client3@local'),    -- C3: client-initiated pending with K
  ('a2460000-0000-0000-0000-0000000000c4','w246-client4@local'),    -- C4: client-initiated pending, withdraws
  ('a2460000-0000-0000-0000-0000000000c5','w246-client5@local'),    -- C5: pending, K declines
  ('a2460000-0000-0000-0000-0000000000c6','w246-client6@local'),    -- C6: pending, K approves then ends
  ('a2460000-0000-0000-0000-0000000000c7','w246-client7@local'),    -- C7: pending, K tries an upsert to cancelled
  ('a2460000-0000-0000-0000-0000000000c8','w246-client8@local'),    -- C8: pending, the service path cancels it
  ('a2460000-0000-0000-0000-0000000000e1','w246-editor@local'),     -- E:  content_manager (not admin)
  ('a2460000-0000-0000-0000-0000000000f1','w246-newcoach@local'),   -- FK: an account that signed up as coach
  ('a2460000-0000-0000-0000-0000000000b1','w246-coach@local'),      -- K:  coach, also holds `support`
  ('a2460000-0000-0000-0000-0000000000ad','w246-admin@local')       -- AD: role admin
on conflict (id) do nothing;
update public.user_profiles set role = 'coach' where id = 'a2460000-0000-0000-0000-0000000000b1';
update public.user_profiles set role = 'admin' where id = 'a2460000-0000-0000-0000-0000000000ad';
update public.user_profiles set role = 'content_manager' where id = 'a2460000-0000-0000-0000-0000000000e1';
update public.user_profiles set role = 'coach' where id = 'a2460000-0000-0000-0000-0000000000f1';
create temp table info(id text, detail text);
update public.user_profiles set first_name = 'Pat', last_name = 'Client' where id = 'a2460000-0000-0000-0000-0000000000c1';
insert into public.admin_role_assignments(user_id, admin_role, granted_by)
values ('a2460000-0000-0000-0000-0000000000b1', 'support', 'a2460000-0000-0000-0000-0000000000ad');
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by) values
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c1','active','client'),
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c3','pending','client'),
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c4','pending','client'),
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c5','pending','client'),
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c6','pending','client'),
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c7','pending','client'),
  ('a2460000-0000-0000-0000-0000000000b1','a2460000-0000-0000-0000-0000000000c8','pending','client');

do $t$
declare
  C  uuid := 'a2460000-0000-0000-0000-0000000000c1';
  C2 uuid := 'a2460000-0000-0000-0000-0000000000c2';
  C3 uuid := 'a2460000-0000-0000-0000-0000000000c3';
  C4 uuid := 'a2460000-0000-0000-0000-0000000000c4';
  C5 uuid := 'a2460000-0000-0000-0000-0000000000c5';
  C6 uuid := 'a2460000-0000-0000-0000-0000000000c6';
  C7 uuid := 'a2460000-0000-0000-0000-0000000000c7';
  C8 uuid := 'a2460000-0000-0000-0000-0000000000c8';
  E  uuid := 'a2460000-0000-0000-0000-0000000000e1';
  FK uuid := 'a2460000-0000-0000-0000-0000000000f1';
  K  uuid := 'a2460000-0000-0000-0000-0000000000b1';
  AD uuid := 'a2460000-0000-0000-0000-0000000000ad';
  sig text := 'public.audit_record_event(text,text,text,uuid,uuid,text,uuid,jsonb,text[])';
  r text; r2 text; n int; n2 int; st text; x uuid;
begin
  -- ── WP3-A1 · audit_record_event is server-only ──────────────────────────────────────────
  perform pg_temp.ok('AU01', not has_function_privilege('authenticated', sig::regprocedure, 'EXECUTE')
                         and not has_function_privilege('anon', sig::regprocedure, 'EXECUTE'),
    'no member role holds EXECUTE on the audit writer');
  n := pg_temp.audits('w246.forged');
  r := pg_temp.run_as(C2, $$select public.audit_record_event(p_action => 'w246.forged', p_category => 'financial',
         p_outcome => 'success')$$);
  perform pg_temp.ok('AU02', r like '42501:%' and pg_temp.audits('w246.forged') = n,
    'a member cannot write a fabricated audit row: '||r);
  perform pg_temp.ok('AU03', has_function_privilege('service_role', sig::regprocedure, 'EXECUTE'),
    'the service role keeps it');
  -- a DEFINER emitter called by a member still writes (241: a member's own role change is refused,
  -- so use the definer rename RPC below; here 241's relationship-insert emitter, fired by a client)
  n := pg_temp.audits('coach_client_relationships.insert');
  r := pg_temp.run_as(C2, format($$insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
         values (%L, %L, 'pending', 'client')$$, K, C2));
  n2 := pg_temp.audits('coach_client_relationships.insert');
  perform pg_temp.ok('AU04', r = 'ok/n=1' and n2 = n + 1,
    'a definer audit emitter fired by a member still records (241 ccr insert): '||r||' audits +'||(n2-n));
  -- leave C2 with no relationship again for the RC rows
  delete from public.coach_client_relationships where coach_id = K and client_id = C2;

  -- ── WP3-B3 · a coach cannot manufacture has_coached() ───────────────────────────────────
  r := pg_temp.run_as(K, format($$insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
         values (%L, %L, 'pending', 'coach')$$, K, C2));
  r2 := pg_temp.run_as(K, format($$update public.coach_client_relationships set status = 'cancelled'
         where coach_id = %L and client_id = %L$$, K, C2));
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C2;
  perform pg_temp.ok('RC01', r = 'ok/n=1' and r2 like '42501:%' and st = 'pending',
    'N -> coach-initiated pending -> coach "cancels": refused (insert '||r||', cancel '||r2||', status '||st||')');
  r := pg_temp.val_as(K, format('public.has_coached(%L)', C2));
  perform pg_temp.ok('RC02', r = 'false', 'that coach has not "coached" the client: has_coached = '||r);
  r := pg_temp.run_as(K, format($$update public.coach_client_relationships set status = 'cancelled'
         where coach_id = %L and client_id = %L$$, K, C3));
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C3;
  perform pg_temp.ok('RC03', r like '42501:%' and st = 'pending' and pg_temp.val_as(K, format('public.has_coached(%L)', C3)) = 'false',
    'a client''s request the coach never accepted cannot be "cancelled" by the coach: '||r||' status '||st);
  r := pg_temp.run_as(K, format($$update public.coach_client_relationships set status = 'rejected'
         where coach_id = %L and client_id = %L$$, K, C5));
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C5;
  perform pg_temp.ok('RC04', r = 'ok/n=1' and st = 'rejected', 'control: the coach declines (rejected): '||r);
  r := pg_temp.run_as(C4, format($$update public.coach_client_relationships set status = 'cancelled'
         where coach_id = %L and client_id = %L$$, K, C4));
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C4;
  perform pg_temp.ok('RC05', r = 'ok/n=1' and st = 'cancelled', 'control: the client withdraws its own request: '||r);
  r := pg_temp.run_as(K, format($$update public.coach_client_relationships set status = 'active'
         where coach_id = %L and client_id = %L$$, K, C6));
  r2 := pg_temp.run_as(K, format($$update public.coach_client_relationships set status = 'cancelled'
         where coach_id = %L and client_id = %L$$, K, C6));
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C6;
  perform pg_temp.ok('RC06', r = 'ok/n=1' and r2 = 'ok/n=1' and st = 'cancelled',
    'control: the coach approves, then ends an ACTIVE relationship: approve '||r||', end '||r2);
  perform pg_temp.ok('RC07', pg_temp.val_as(K, format('public.has_coached(%L)', C6)) = 'true',
    'control: a coach that really coached keeps has_coached after the end');
  r := pg_temp.run_as(K, format($$insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
         values (%L, %L, 'pending', 'coach') on conflict (coach_id, client_id) do update set status = 'cancelled'$$, K, C7));
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C7;
  perform pg_temp.ok('RC08', r not like 'ok/n=1' and st = 'pending',
    'nor through an upsert (INSERT ... ON CONFLICT DO UPDATE status): '||r||' status '||st);
  update public.coach_client_relationships set status = 'cancelled' where coach_id = K and client_id = C8;
  select status into st from public.coach_client_relationships where coach_id = K and client_id = C8;
  perform pg_temp.ok('RC09', st = 'cancelled', 'control: the service path (no signed-in user) still cancels a pending row: '||st);

  -- ── WP3-B2 · only a coach or an editor publishes globally ───────────────────────────────
  r := pg_temp.run_as(C2, format($$insert into public.custom_exercises(name, coach_id, visibility, submission_status)
         values ('W246 Bench Press', %L, 'global', 'approved')$$, C2));
  perform pg_temp.ok('EX01', r like '42501:%', 'a client cannot publish an exercise to the global library: '||r);
  r := pg_temp.run_as(C2, format($$insert into public.custom_exercises(name, coach_id, visibility, submission_status)
         values ('W246 private approved', %L, 'private', 'approved')$$, C2));
  perform pg_temp.ok('EX02', r like '42501:%', 'nor mark one approved: '||r);
  r := pg_temp.run_as(C2, format($$insert into public.custom_exercises(name, coach_id, visibility)
         values ('W246 my private', %L, 'private')$$, C2));
  perform pg_temp.ok('EX03', r = 'ok/n=1', 'control: a member keeps a private exercise: '||r);
  r := pg_temp.run_as(C2, format($$update public.custom_exercises set visibility = 'global'
         where coach_id = %L and name = 'W246 my private'$$, C2));
  select visibility into st from public.custom_exercises where coach_id = C2 and name = 'W246 my private';
  perform pg_temp.ok('EX04', r like '42501:%' and st = 'private', 'nor move its private exercise into global: '||r||' visibility '||st);
  r := pg_temp.run_as(K, format($$insert into public.custom_exercises(name, coach_id, visibility, submission_status)
         values ('W246 Coach Row', %L, 'global', 'approved')$$, K));
  perform pg_temp.ok('EX05', r = 'ok/n=1',
    'control: a coach''s global exercise still goes live as the app does today (OD-10/OD-32 undecided): '||r);
  r := pg_temp.run_as(K, format($$insert into public.custom_exercises(name, coach_id, visibility, submission_status)
         values ('W246 Coach Pending', %L, 'global', 'pending')$$, K));
  r2 := pg_temp.run_as(AD, $$update public.custom_exercises set submission_status = 'approved' where name = 'W246 Coach Pending'$$);
  select submission_status into st from public.custom_exercises where name = 'W246 Coach Pending';
  perform pg_temp.ok('EX06', r = 'ok/n=1' and r2 = 'ok/n=1' and st = 'approved',
    'control: an admin (a content editor) approves a submission: '||r2||' status '||st);
  r := pg_temp.run_as(C2, format($$update public.custom_exercises set name = 'W246 my private renamed'
         where coach_id = %L and name = 'W246 my private'$$, C2));
  perform pg_temp.ok('EX07', r = 'ok/n=1', 'control: a member edits its private exercise''s other fields: '||r);
  r := pg_temp.run_as(E, format($$insert into public.custom_exercises(name, coach_id, visibility, submission_status)
         values ('W246 Editor Row', %L, 'global', 'approved')$$, E));
  perform pg_temp.ok('EX08', r = 'ok/n=1', 'control: a content editor (not an admin) publishes: '||r);
  -- RESIDUAL (re-review: B2 PARTLY): any account that signed up with the coach role publishes.
  -- Measured, not judged: who may publish is OD-10 / OD-32 (and coach approval, OD-17).
  r := pg_temp.run_as(FK, format($$insert into public.custom_exercises(name, coach_id, visibility, submission_status)
         values ('W246 New Coach Row', %L, 'global', 'approved')$$, FK));
  insert into info values ('EX-R1', 'B2 residual: a just-signed-up coach-role account publishes global+approved: '||r);

  -- ── WP3-A4 · the capability matrix is audited ───────────────────────────────────────────
  n := pg_temp.audits('admin_role_capabilities.insert');
  r := pg_temp.run_as(AD, $$insert into public.admin_role_capabilities(admin_role, area, verb) values ('viewer', 'W246Area', 'view')$$);
  perform pg_temp.ok('AC01', r = 'ok/n=1' and pg_temp.audits('admin_role_capabilities.insert') = n + 1,
    'an admin granting a capability leaves an audit row: '||r||' audits +'||(pg_temp.audits('admin_role_capabilities.insert') - n));
  n := pg_temp.audits('admin_role_capabilities.delete');
  r := pg_temp.run_as(AD, $$delete from public.admin_role_capabilities where area = 'W246Area'$$);
  perform pg_temp.ok('AC02', r = 'ok/n=1' and pg_temp.audits('admin_role_capabilities.delete') = n + 1,
    'and revoking one: '||r);
  r := pg_temp.run_as(AD, $$insert into public.admin_role_capabilities(admin_role, area, verb) values ('viewer', 'W246Area2', 'view')$$);
  n := pg_temp.audits('admin_role_capabilities.update');
  r := pg_temp.run_as(AD, $$update public.admin_role_capabilities set verb = 'update' where area = 'W246Area2'$$);
  perform pg_temp.ok('AC04', r = 'ok/n=1' and pg_temp.audits('admin_role_capabilities.update') = n + 1,
    'and changing one (UPDATE): '||r);
  r := pg_temp.run_as(C2, $$insert into public.admin_role_capabilities(admin_role, area, verb) values ('support', 'Users', 'manage')$$);
  perform pg_temp.ok('AC03', r not like 'ok%' or r = 'ok/n=0', 'control: a member still cannot write the matrix: '||r);

  -- ── WP3-A12 · the commission rate is a number in [0, 1] (written as the admin app does) ───
  r := pg_temp.run_as(AD, $$insert into public.platform_settings(key, value) values ('marketplace_commission_rate', '-0.0500')
         on conflict (key) do update set value = excluded.value$$);
  perform pg_temp.ok('PS01', r like '23514:%', 'a negative commission rate is refused: '||r);
  r := pg_temp.run_as(AD, $$insert into public.platform_settings(key, value) values ('marketplace_commission_rate', '1.5000')
         on conflict (key) do update set value = excluded.value$$);
  perform pg_temp.ok('PS02', r like '23514:%', 'a rate above 1 is refused: '||r);
  r := pg_temp.run_as(AD, $$insert into public.platform_settings(key, value) values ('marketplace_commission_rate', 'ten percent')
         on conflict (key) do update set value = excluded.value$$);
  perform pg_temp.ok('PS03', r like '23514:%', 'a non-number is refused: '||r);
  r := pg_temp.run_as(AD, $$insert into public.platform_settings(key, value) values ('marketplace_commission_rate', '0.1250')
         on conflict (key) do update set value = excluded.value$$);
  perform pg_temp.ok('PS04', r = 'ok/n=1', 'control: the app''s own shape (0.1250) is accepted: '||r);
  r := pg_temp.run_as(AD, $$insert into public.platform_settings(key, value) values ('w246_other_setting', 'any text')
         on conflict (key) do update set value = excluded.value$$);
  perform pg_temp.ok('PS05', r = 'ok/n=1', 'control: other settings are untouched by the rule: '||r);

  -- ── WP3-A15 · exercise_name_key KEEPS member EXECUTE (a revoke broke publishing) ──────────
  perform pg_temp.ok('NK01', has_function_privilege('authenticated', 'public.exercise_name_key(text)'::regprocedure, 'EXECUTE'),
    'pin: members keep EXECUTE on the pure exercise_name_key -- a global+approved insert evaluates it under the member''s role (WP3-A15 not applied)');

  -- ── RR-2 (SQL side) · every Edge .mjs RPC call site is executable by the role that calls it ─
  -- RR4-1: each of the six must exist exactly once (no overload can mask a revoked one; a missing one FAILs).
  perform pg_temp.ok('MJ01', (select count(*) = 6 and bool_and(fn_ok) from (
      select c.fn, count(p.oid) = 1 and coalesce(bool_or(has_function_privilege(c.rl, p.oid, 'EXECUTE')), false) fn_ok
        from (values ('record_checkout_outcome','service_role'), ('activate_paid_relationship','service_role'),
                     ('event_seats_left','service_role'), ('notify_once','service_role'),
                     ('enqueue_weekly_checkin_reminders','service_role'), ('client_plan','authenticated')) c(fn, rl)
        left join pg_proc p on p.proname = c.fn and p.pronamespace = 'public'::regnamespace
       group by c.fn) t),
    'the six RPCs called from .mjs modules (checkout_fulfilment, plan_gate, notify, reminders) each exist once and are executable by their caller role');
  perform pg_temp.ok('MJ02', not coalesce((select bool_or(has_function_privilege(rl, p.oid, 'EXECUTE'))
      from pg_proc p cross join (values ('authenticated'), ('anon')) r(rl)
      where p.pronamespace = 'public'::regnamespace
       and p.proname in ('record_checkout_outcome','activate_paid_relationship','event_seats_left','notify_once','enqueue_weekly_checkin_reminders')), true),
    'and the service-only ones (event_seats_left included) are executable by neither members nor anon');
  -- RR4-1 negative: with one of the six renamed away the MJ01 predicate must be false.
  alter function public.notify_once(text,uuid,text,text,text,jsonb) rename to notify_once_rr4;
  perform pg_temp.ok('MJ03', not (select count(*) = 6 and bool_and(fn_ok) from (
      select c.fn, count(p.oid) = 1 and coalesce(bool_or(has_function_privilege(c.rl, p.oid, 'EXECUTE')), false) fn_ok
        from (values ('record_checkout_outcome','service_role'), ('activate_paid_relationship','service_role'),
                     ('event_seats_left','service_role'), ('notify_once','service_role'),
                     ('enqueue_weekly_checkin_reminders','service_role'), ('client_plan','authenticated')) c(fn, rl)
        left join pg_proc p on p.proname = c.fn and p.pronamespace = 'public'::regnamespace
       group by c.fn) t),
    'negative control: MJ01''s predicate is false when one of the six is missing');
  alter function public.notify_once_rr4(text,uuid,text,text,text,jsonb) rename to notify_once;

  -- ── WP3-A9 / RR-1 · a support-holding coach renames only through the audited RPC ─────────
  r := pg_temp.run_as(K, format($$update public.user_profiles set first_name = 'Hacked' where id = %L$$, C));
  select first_name into st from public.user_profiles where id = C;
  perform pg_temp.ok('RN01', r like '42501:%' and st = 'Pat',
    'a support-holding coach cannot rename its own client by a direct UPDATE: '||r||' first_name '||st);
  n := pg_temp.audits('user_profiles.name.set');
  r := pg_temp.run_as(K, format($$select public.admin_update_user_name(%L, '  Patricia ', null)$$, C));
  select first_name into st from public.user_profiles where id = C;
  perform pg_temp.ok('RN02', r = 'ok/n=1' and st = 'Patricia' and pg_temp.audits('user_profiles.name.set') = n + 1,
    'control: the audited RPC renames (trimmed) and records it: '||r||' first_name '||st);
  perform pg_temp.ok('RN03', current_setting('circle12.admin_rename', true) is distinct from 'on',
    'the rename flag is down again after the RPC');
  r := pg_temp.run_as(K, format($$select public.admin_update_user_name(%L, %L, null)$$, C, repeat('x', 101)));
  perform pg_temp.ok('RN04', r like '22023:%', 'control: the RPC still caps the length: '||r);
  r := pg_temp.run_as(C, format($$update public.user_profiles set first_name = 'Pat' where id = %L$$, C));
  perform pg_temp.ok('RN05', r = 'ok/n=1', 'control: a member renames itself: '||r);
  r := pg_temp.run_as(C2, format($$select public.admin_update_user_name(%L, 'Nope', null)$$, C));
  perform pg_temp.ok('RN06', r like '42501:%', 'control: a member without the Users-update capability cannot use the RPC: '||r);
  r := pg_temp.run_as(K, format($$update public.user_profiles set fitness_goal = 'x' where id = %L$$, C));
  perform pg_temp.ok('RN07', r like '42501:%', 'control: 232 still refuses the coach any declared field: '||r);
end
$t$;

select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
select 'INFO|' || id || '|' || detail from info order by id;
rollback;
