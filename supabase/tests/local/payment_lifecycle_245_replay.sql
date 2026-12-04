-- Migration 245 regression (Phase 6 WP1; payment review R2-8 and R2-9). LOCAL REPLAY only (loopback
-- scratch DB). One transaction, always ROLLED BACK. Output: `PASS|id|detail` / `FAIL|id|detail`.
--
--   U01-U15  R2-8 record_subscription_review: unknown LIVE subscriptions are queued (never granted),
--            redelivery / stale / out-of-order events are idempotent, incomplete ones are not queued,
--            known rows are not queued, reconciliation marks the review 'matched', unexpected prices
--            on known platform rows are queued, server-only writer, admin-only reader
--   C01-C10  R2-9 schedule_coaching_end: the period-end flag and the "coaching_ending" notice commit
--            together, once; a failed notice leaves nothing changed and the retry sends it
--   PR1-PR4  115's freeze on the Stripe ids and the membership tier (WP2 MR-2)
--   E01-E11  R2-9 end_coaching_for_subscription: the relationship end and the "coaching_ended"
--            notice commit together, once; billing ends only ACTIVE coaching, the client path any
--            live one; another coach is untouched; an already-ended relationship is not re-notified
-- On 000-244 the harness stops with PSQL-ERROR (exit 5): the objects do not exist. The before/after
-- BEHAVIOUR of R2-8/R2-9 is shown by supabase/tests/functions/payment_lifecycle_r2_8_r2_9.test.mjs
-- (it fails on the previous stripe-webhook / cancel-subscription). On 000-245 every row PASSes.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

-- Service path (no signed-in user): evaluate a scalar expression; '<value>' or 'ERR <sqlstate>:<msg>'.
create function pg_temp.val(expr text) returns text language plpgsql as $$
declare v text;
begin
  begin execute 'select (' || expr || ')::text' into v;
  exception when others then v := 'ERR ' || sqlstate || ':' || left(sqlerrm, 70); end;
  return coalesce(v, 'null');
end $$;

-- As a signed-in member: the scalar or 'ERR <sqlstate>'.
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

-- As a signed-in member: run a statement; 'ok/n=<rows>' or '<sqlstate>:<message>'.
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

-- Fixtures ---------------------------------------------------------------------------------
insert into auth.users(id, email) values
  ('a2450000-0000-0000-0000-0000000000c1','p245-client@local'),
  ('a2450000-0000-0000-0000-0000000000c2','p245-client2@local'),
  ('a2450000-0000-0000-0000-0000000000c3','p245-client3@local'),
  ('a2450000-0000-0000-0000-0000000000b1','p245-coach@local'),
  ('a2450000-0000-0000-0000-0000000000b2','p245-coach2@local'),
  ('a2450000-0000-0000-0000-0000000000ad','p245-admin@local')
on conflict (id) do nothing;
update public.user_profiles set first_name = 'Pat', last_name = 'Client' where id = 'a2450000-0000-0000-0000-0000000000c1';
update public.user_profiles set role = 'coach' where id in ('a2450000-0000-0000-0000-0000000000b1','a2450000-0000-0000-0000-0000000000b2');
insert into public.admin_role_assignments(user_id, admin_role, granted_by)
select 'a2450000-0000-0000-0000-0000000000ad', c.admin_role, 'a2450000-0000-0000-0000-0000000000ad'
  from public.admin_role_capabilities c where c.area = 'Monetization' and c.verb = 'view' limit 1;

-- Notice failure switch for the atomicity rows (C04, E03): a BEFORE INSERT trigger that refuses a
-- notification while pg_temp-visible flag is on.
create table public._p245_fail(on_ boolean);
insert into public._p245_fail values (false);
create function public._p245_refuse_notice() returns trigger language plpgsql as $$
begin
  if (select on_ from public._p245_fail limit 1) then raise exception 'p245: notice insert refused (test)'; end if;
  return NEW;
end $$;
create trigger _p245_refuse_notice before insert on public.notifications
  for each row execute function public._p245_refuse_notice();

do $t$
declare
  C  uuid := 'a2450000-0000-0000-0000-0000000000c1';
  C2 uuid := 'a2450000-0000-0000-0000-0000000000c2';
  C3 uuid := 'a2450000-0000-0000-0000-0000000000c3';
  K  uuid := 'a2450000-0000-0000-0000-0000000000b1';
  K2 uuid := 'a2450000-0000-0000-0000-0000000000b2';
  AD uuid := 'a2450000-0000-0000-0000-0000000000ad';
  t0 timestamptz := '2026-12-01T00:00:00Z';
  r text; r2 text; n int; n2 int;
  s_coach uuid; s_plat uuid; s_pkg uuid; s_c3 uuid; s_w uuid; s_old uuid; s_new uuid; s_rj uuid; s_unpaid uuid; s_end uuid; s_pc uuid;
begin
  -- ── R2-8 · unknown and unexpected subscriptions ─────────────────────────────────────────
  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_1','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_unknown','active','cus_x','price_x','{"kind":"coach"}')$$);
  select count(*) into n from public.stripe_subscription_reviews where stripe_subscription_id='sub_unknown' and state='open';
  perform pg_temp.ok('U01', r = 'recorded' and n = 1, 'a live subscription with no local row is queued for review: '||r||' open='||n);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_1','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_unknown','active','cus_x','price_x','{"kind":"coach"}')$$);
  select count(*) into n from public.stripe_subscription_reviews where stripe_subscription_id='sub_unknown';
  perform pg_temp.ok('U02', r = 'already_recorded' and n = 1, 'a redelivered event changes nothing: '||r||' rows='||n);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_2','customer.subscription.updated',
         '2026-12-02T00:00:00Z','sub_unknown','past_due','cus_x','price_x','{}')$$);
  select stripe_status into r2 from public.stripe_subscription_reviews where stripe_subscription_id='sub_unknown';
  perform pg_temp.ok('U03', r = 'updated' and r2 = 'past_due', 'a newer event keeps the status current: '||r||' status='||r2);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_0','customer.subscription.updated',
         '2026-11-30T00:00:00Z','sub_unknown','active','cus_x','price_x','{}')$$);
  select stripe_status into r2 from public.stripe_subscription_reviews where stripe_subscription_id='sub_unknown';
  perform pg_temp.ok('U04', r = 'stale_event' and r2 = 'past_due', 'an OLDER event delivered late does not roll the status back: '||r||' status='||r2);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_3','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_incomplete','incomplete','cus_y',null,'{}')$$);
  select count(*) into n from public.stripe_subscription_reviews where stripe_subscription_id='sub_incomplete';
  perform pg_temp.ok('U05', r = 'ignored_not_live' and n = 0, 'an incomplete subscription (every checkout''s first state) is not queued: '||r||' rows='||n);

  insert into public.subscriptions(user_id, kind, status, stripe_subscription_id) values (C, 'self_guided', 'canceled', 'sub_known_canceled');
  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_4','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_known_canceled','active','cus_z',null,'{}')$$);
  select count(*) into n from public.stripe_subscription_reviews where stripe_subscription_id='sub_known_canceled';
  perform pg_temp.ok('U06', r = 'known' and n = 0, 'a subscription with a local row (K-23''s canceled one) is not "unknown": '||r||' rows='||n);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_5','customer.subscription.deleted',
         '2026-12-03T00:00:00Z','sub_unknown','canceled','cus_x','price_x','{}')$$);
  select stripe_status into r2 from public.stripe_subscription_reviews where stripe_subscription_id='sub_unknown';
  perform pg_temp.ok('U07', r = 'updated' and r2 = 'canceled', 'a queued subscription''s later deletion is recorded on its review: '||r||' status='||r2);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_6','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_late_checkout','trialing',null,null,'{}')$$);
  insert into public.subscriptions(user_id, kind, status, stripe_subscription_id) values (C2, 'ai_guided', 'active', 'sub_late_checkout');
  select state || '/' || (resolved_at is not null)::text into r2 from public.stripe_subscription_reviews where stripe_subscription_id='sub_late_checkout';
  perform pg_temp.ok('U08', r = 'recorded' and r2 = 'matched/true',
    'reconciliation: a checkout completion delivered after the subscription event marks the review matched: '||r||' '||r2);

  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_7','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_no_meta','active',null,null,null)$$);
  select (stripe_customer_id is null)::text || '/' || metadata::text into r2 from public.stripe_subscription_reviews where stripe_subscription_id='sub_no_meta';
  perform pg_temp.ok('U09', r = 'recorded' and r2 = 'true/{}', 'missing customer and metadata are still queued (never dropped): '||r||' '||coalesce(r2,'none'));

  insert into public.subscriptions(user_id, kind, status, stripe_subscription_id) values (C3, 'self_guided', 'active', 'sub_plat_odd_price');
  r := pg_temp.val($$public.record_subscription_review('unexpected_price','evt_8','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_plat_odd_price','active','cus_q','price_unsold','{}')$$);
  r2 := pg_temp.val($$public.record_subscription_review('unexpected_price','evt_9','customer.subscription.updated',
         '2026-12-01T00:00:00Z','sub_nobody','active','cus_q','price_unsold','{}')$$);
  select count(*) into n from public.stripe_subscription_reviews where reason = 'unexpected_price';
  perform pg_temp.ok('U10', r = 'recorded' and r2 = 'unknown' and n = 1,
    'a known platform subscription on an unsold price is queued; an unknown one is not double-filed: '||r||' / '||r2||' rows='||n);

  select count(*) into n from public.subscriptions where stripe_subscription_id in ('sub_unknown','sub_no_meta');
  perform pg_temp.ok('U11', n = 0, 'queuing grants nothing: no local subscription exists for a queued unknown one: '||n);

  r  := pg_temp.val_as(C, $$(select count(*) from public.stripe_subscription_reviews)$$);
  r2 := pg_temp.val_as(AD, $$(select count(*) from public.stripe_subscription_reviews)$$);
  perform pg_temp.ok('U12', r = '0' and r2::int >= 3, 'a member reads no review; a Monetization/view admin reads the queue: member='||r||' admin='||r2);

  r := pg_temp.val_as(C, $$public.record_subscription_review('unknown_subscription','evt_x','t','2026-12-01','sub_forged','active',null,null,'{}')$$);
  r2 := pg_temp.val_as(C, $$(select count(*) from public.notifications)$$);
  perform pg_temp.ok('U13', r like 'ERR 42501%', 'a member cannot write the queue (service_role only): '||r);

  r := pg_temp.val($$public.record_subscription_review('refund_please','evt_y','t','2026-12-01','sub_q','active',null,null,'{}')$$);
  r2 := pg_temp.val($$public.record_subscription_review('unknown_subscription',null,'t','2026-12-01','sub_q','active',null,null,'{}')$$);
  perform pg_temp.ok('U14', r like 'ERR 22023%' and r2 like 'ERR 22023%', 'an unknown reason or a missing event id is refused: '||r||' / '||r2);

  -- ── R2-9 · schedule_coaching_end ────────────────────────────────────────────────────────
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C, 'coach', K, 'active', 'sub_coach') returning id into s_coach;
  insert into public.subscriptions(user_id, kind, status, stripe_subscription_id)
  values (C, 'ai_guided', 'active', 'sub_plat') returning id into s_plat;
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by) values (K, C, 'active', 'client');
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by) values (K2, C, 'active', 'client');

  r := pg_temp.val(format('public.schedule_coaching_end(%L, %L)', s_coach, '2027-01-03T00:00:00Z'));
  select count(*) into n from public.notifications where recipient_id = K and type = 'coaching_ending';
  select body into r2 from public.notifications where recipient_id = K and type = 'coaching_ending' limit 1;
  perform pg_temp.ok('C01', r = '{"changed": true, "notified": true}' and n = 1 and r2 like 'Pat Client has cancelled. Coaching continues until Sun Jan 03 2027%',
    'the first period-end cancel sets the flag and tells the coach once: '||r||' notices='||n||' body='||coalesce(r2,''));

  r := pg_temp.val(format('public.schedule_coaching_end(%L, %L)', s_coach, '2027-01-03T00:00:00Z'));
  select count(*) into n from public.notifications where recipient_id = K and type = 'coaching_ending';
  perform pg_temp.ok('C02', r = '{"changed": false, "notified": false}' and n = 1, 'a repeated cancel (retry, double tap) tells nobody again: '||r||' notices='||n);

  r := pg_temp.val(format('public.schedule_coaching_end(%L, null)', s_plat));
  select count(*) into n from public.notifications where type = 'coaching_ending';
  perform pg_temp.ok('C03', r = '{"changed": true, "notified": false}' and n = 1, 'a platform membership''s period-end cancel notifies no coach: '||r);

  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C3, 'package_monthly', K, 'active', 'sub_pkg') returning id into s_pkg;
  update public._p245_fail set on_ = true;
  r := pg_temp.val(format('public.schedule_coaching_end(%L, null)', s_pkg));
  select cancel_at_period_end::text into r2 from public.subscriptions where id = s_pkg;
  update public._p245_fail set on_ = false;
  perform pg_temp.ok('C04', r like 'ERR%' and coalesce(r2,'false') = 'false',
    'a failed notice leaves the flag UNSET (nothing half-done; the retry will do both): '||r||' flag='||coalesce(r2,'null'));
  r := pg_temp.val(format('public.schedule_coaching_end(%L, null)', s_pkg));
  select count(*) into n from public.notifications where recipient_id = K and type = 'coaching_ending'
     and data->>'subscription_id' = s_pkg::text;
  select body into r2 from public.notifications where recipient_id = K and type = 'coaching_ending' and data->>'subscription_id' = s_pkg::text;
  perform pg_temp.ok('C05', r = '{"changed": true, "notified": true}' and n = 1 and r2 like '%until the end of their paid period%',
    'the retry after a failed notice sets the flag and sends the notice exactly once: '||r||' notices='||n);

  -- ── R2-9 · end_coaching_for_subscription ───────────────────────────────────────────────
  r := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_coach, 'billing'));
  select count(*) into n from public.notifications where recipient_id = K and type = 'coaching_ended';
  select status || '/' || cancelled_by || '/' || cancel_reason into r2 from public.coach_client_relationships where coach_id = K and client_id = C;
  perform pg_temp.ok('E01', r = '{"ended": 1, "notified": true}' and n = 1 and r2 = 'cancelled/billing/subscription_ended',
    'the subscription ending ends ITS coaching and tells that coach once: '||r||' notices='||n||' rel='||r2);

  r := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_coach, 'billing'));
  select count(*) into n from public.notifications where recipient_id = K and type = 'coaching_ended';
  perform pg_temp.ok('E02', r = '{"ended": 0, "notified": false}' and n = 1, 'a redelivered deletion (or a retry) tells nobody again: '||r||' notices='||n);

  select status into r2 from public.coach_client_relationships where coach_id = K2 and client_id = C;
  perform pg_temp.ok('E03', r2 = 'active', 'the client''s OTHER coach is untouched (J30): '||r2);

  -- a relationship the client already ended from the app: no "coaching ended" from the subscription
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C2, 'coach', K2, 'active', 'sub_c2') returning id into s_c3;
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by, cancelled_by)
  values (K2, C2, 'cancelled', 'client', 'client');
  r  := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_c3, 'client'));
  r2 := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_c3, 'billing'));
  select count(*) into n from public.notifications where recipient_id = K2 and type = 'coaching_ended';
  perform pg_temp.ok('E04', r = '{"ended": 0, "notified": false}' and r2 = r and n = 0,
    'an already-ended relationship is not ended or announced again by either path: '||r||' / '||r2||' notices='||n);

  -- billing ends only ACTIVE coaching; the client path ends a live non-active one (pending)
  delete from public.coach_client_relationships where coach_id = K2 and client_id = C2;
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by) values (K2, C2, 'pending', 'client');
  r  := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_c3, 'billing'));
  select status into r2 from public.coach_client_relationships where coach_id = K2 and client_id = C2;
  perform pg_temp.ok('E05', r = '{"ended": 0, "notified": false}' and r2 = 'pending', 'billing ends only ACTIVE coaching (a pending request stays): '||r||' rel='||r2);
  update public._p245_fail set on_ = true;
  r  := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_c3, 'client'));
  select status into r2 from public.coach_client_relationships where coach_id = K2 and client_id = C2;
  update public._p245_fail set on_ = false;
  perform pg_temp.ok('E06', r like 'ERR%' and r2 = 'pending', 'a failed notice leaves the relationship as it was (nothing half-done): '||r||' rel='||r2);
  r  := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_c3, 'client'));
  select status || '/' || cancelled_by into r2 from public.coach_client_relationships where coach_id = K2 and client_id = C2;
  select count(*) into n from public.notifications where recipient_id = K2 and type = 'coaching_ended';
  select body into r from public.notifications where recipient_id = K2 and type = 'coaching_ended' limit 1;
  perform pg_temp.ok('E07', r2 = 'cancelled/client' and n = 1
      and r = (select coalesce(nullif(btrim(concat_ws(' ', first_name, last_name)), ''), 'A client')
                 from public.user_profiles where id = C2) || ' has cancelled their coaching subscription.',
    'the retry ends it and tells the coach exactly once (client copy): rel='||r2||' notices='||n||' body='||coalesce(r,''));

  r  := pg_temp.val_as(C, format('public.end_coaching_for_subscription(%L, %L)', s_coach, 'client'));
  r2 := pg_temp.val_as(C, format('public.schedule_coaching_end(%L, null)', s_coach));
  n2 := 0;
  begin perform public.end_coaching_for_subscription(s_coach, 'refund'); exception when others then n2 := 1; end;
  perform pg_temp.ok('E08', r like 'ERR 42501%' and r2 like 'ERR 42501%' and n2 = 1,
    'members cannot call either function; an unknown "by" is refused: '||r||' / '||r2||' badby_refused='||n2);

  -- PR1-PR4 (Phase 6 WP2, methodology review MR-2): 115's freeze -- a member never writes the Stripe ids
  -- create-portal-session and the webhook trust, nor its own membership tier.
  r := pg_temp.run_as(C, format('update public.user_profiles set stripe_customer_id = ''cus_forged'' where id = %L', C));
  perform pg_temp.ok('PR1', r like '42501%', 'a member cannot point its profile at another Stripe customer: '||r);
  r := pg_temp.run_as(C, format('update public.user_profiles set stripe_account_id = ''acct_forged'', stripe_charges_enabled = true where id = %L', C));
  perform pg_temp.ok('PR2', r like '42501%', 'a member cannot set its own Stripe Connect account or state: '||r);
  r := pg_temp.run_as(C, format('update public.user_profiles set membership_tier = ''elite'' where id = %L', C));
  perform pg_temp.ok('PR3', r like '42501%', 'a member cannot set its own membership tier: '||r);
  r := pg_temp.run_as(C, format('update public.user_profiles set first_name = ''Pat'' where id = %L', C));
  perform pg_temp.ok('PR4', r = 'ok/n=1', 'positive control: a member still edits its own name: '||r);

  -- ── WP1 review W1-1: the notice is keyed on itself, not on a flag the webhook also writes ──
  -- The webhook's customer.subscription.updated (triggered by cancel-subscription's own Stripe call,
  -- or a Billing Portal cancel) sets cancel_at_period_end BEFORE the function runs.
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id, cancel_at_period_end, current_period_end)
  values (C3, 'coach', K2, 'active', 'sub_w', true, '2027-02-01T00:00:00Z') returning id into s_w;
  r := pg_temp.val(format('public.schedule_coaching_end(%L, %L)', s_w, '2027-02-01T00:00:00Z'));
  select count(*) into n from public.notifications where type = 'coaching_ending' and data->>'subscription_id' = s_w::text;
  perform pg_temp.ok('C06', r = '{"changed": false, "notified": true}' and n = 1,
    'W1-1: the flag already set by the webhook still lets the coach be told, once: '||r||' notices='||n);
  r := pg_temp.val(format('public.schedule_coaching_end(%L, %L)', s_w, '2027-02-01T00:00:00Z'));
  select count(*) into n from public.notifications where type = 'coaching_ending' and data->>'subscription_id' = s_w::text;
  perform pg_temp.ok('C07', r = '{"changed": false, "notified": false}' and n = 1,
    'webhook and cancel-subscription both reporting the same period tell the coach once: '||r||' notices='||n);
  update public.subscriptions set cancel_at_period_end = false where id = s_w;     -- the client un-cancels
  r := pg_temp.val(format('public.schedule_coaching_end(%L, %L)', s_w, '2027-02-01T00:00:00Z'));
  select count(*) into n from public.notifications where type = 'coaching_ending' and data->>'subscription_id' = s_w::text;
  perform pg_temp.ok('C08', r = '{"changed": true, "notified": true}' and n = 2,
    'un-cancel then cancel again in the same period is a new cancellation and is told again: '||r||' notices='||n);
  -- C10 (WP2 mutant X10 survived): the WEBHOOK's path -- Stripe reports the un-cancel, then the new
  -- cancel (both plain writes of cancel_at_period_end), then the function runs with the flag already
  -- true. Only the reset trigger lets this second cancellation be told.
  update public.subscriptions set cancel_at_period_end = false where id = s_w;
  update public.subscriptions set cancel_at_period_end = true where id = s_w;
  r := pg_temp.val(format('public.schedule_coaching_end(%L, %L)', s_w, '2027-02-01T00:00:00Z'));
  select count(*) into n from public.notifications where type = 'coaching_ending' and data->>'subscription_id' = s_w::text;
  perform pg_temp.ok('C10', r = '{"changed": false, "notified": true}' and n = 3,
    'webhook path: an un-cancel then a new cancel reported as plain writes is told again: '||r||' notices='||n);
  -- C09 (WP2 mutant X02 survived): a PLATFORM membership row that happens to carry a coach id tells no coach.
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C3, 'ai_guided', K, 'active', 'sub_plat_coachid') returning id into s_pc;
  r := pg_temp.val(format('public.schedule_coaching_end(%L, null)', s_pc));
  select count(*) into n from public.notifications where type = 'coaching_ending' and data->>'subscription_id' = s_pc::text;
  perform pg_temp.ok('C09', r = '{"changed": true, "notified": false}' and n = 0,
    'a platform membership carrying a coach id notifies no coach: '||r||' notices='||n);

  -- ── W1-6: a subscription ending does not end coaching another LIVE subscription still pays for ──
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C3, 'coach', K, 'canceled', 'sub_old') returning id into s_old;
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C3, 'coach', K, 'active', 'sub_new') returning id into s_new;
  delete from public.coach_client_relationships where coach_id = K and client_id = C3;
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by) values (K, C3, 'active', 'client');
  r := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_old, 'billing'));
  select status into r2 from public.coach_client_relationships where coach_id = K and client_id = C3;
  select count(*) into n from public.notifications where recipient_id = K and type = 'coaching_ended' and data->>'client_id' = C3::text;
  perform pg_temp.ok('E09', r like '{"ended": 0%' and r2 = 'active' and n = 0,
    'W1-6: an old subscription''s late deletion does not end coaching a live one pays for: '||r||' rel='||r2||' notices='||n);

  -- ── W1-9: the client path ends a live request or coaching only (not a rejected / suspended row) ──
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C2, 'package_monthly', K, 'canceled', 'sub_rj') returning id into s_rj;
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by) values (K, C2, 'rejected', 'client');
  r := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_rj, 'client'));
  select status into r2 from public.coach_client_relationships where coach_id = K and client_id = C2;
  perform pg_temp.ok('E10', r like '{"ended": 0%' and r2 = 'rejected',
    'W1-9: a rejected request is not relabelled cancelled-by-client nor announced: '||r||' rel='||r2);

  -- ── W1-8: a matched review re-opens when the local row is gone and Stripe still bills ──
  delete from public.subscriptions where stripe_subscription_id = 'sub_late_checkout';
  r := pg_temp.val($$public.record_subscription_review('unknown_subscription','evt_20','customer.subscription.updated',
         '2026-12-05T00:00:00Z','sub_late_checkout','active',null,null,'{}')$$);
  select state || '/' || (resolved_at is null)::text into r2 from public.stripe_subscription_reviews where stripe_subscription_id = 'sub_late_checkout';
  perform pg_temp.ok('U15', r = 'updated' and r2 = 'open/true',
    'W1-8: a once-matched subscription with no local row any more is back in the open queue: '||r||' '||r2);

  -- ── re-review W2-3: only a subscription that is really collecting keeps the coaching alive ──
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C, 'package_monthly', K2, 'unpaid', 'sub_unpaid') returning id into s_unpaid;
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id, current_period_end)
  values (C, 'coach', K2, 'canceled', 'sub_end', now() - interval '1 day') returning id into s_end;
  insert into public.subscriptions(user_id, kind, coach_id, status, stripe_subscription_id)
  values (C, 'coach', K2, 'active', null);                                       -- a stale row with no Stripe id
  update public.coach_client_relationships set status = 'active', cancelled_by = null where coach_id = K2 and client_id = C;
  r := pg_temp.val(format('public.end_coaching_for_subscription(%L, %L)', s_end, 'billing'));
  select status into r2 from public.coach_client_relationships where coach_id = K2 and client_id = C;
  perform pg_temp.ok('E11', r = '{"ended": 1, "notified": true}' and r2 = 'cancelled',
    'W2-3: an unpaid (retries exhausted) subscription or a row with no Stripe id does not keep unpaid coaching alive: '||r||' rel='||r2);
end
$t$;

select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
rollback;
