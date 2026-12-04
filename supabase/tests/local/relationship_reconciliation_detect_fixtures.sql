-- Fixtures for relationship_reconciliation_detect_replay.sh (LOOPBACK ONLY; written into a throwaway
-- copy and COMMITTED, because the detector itself only runs in a READ ONLY transaction).
-- One pair per class, keyed by the expected class in the coach's email, plus clean pairs that must
-- produce no finding. All as postgres (service path); triggers that stamp activation run as usual.
begin;
create temp table fx(tag text primary key, k uuid, c uuid);
insert into fx select t, md5('recon-k-'||t)::uuid, md5('recon-c-'||t)::uuid from unnest(array[
  'TWO_LIVE','ENDED_LIVE','SUSP_LIVE','NO_REL','SUB_ENDED','PAID_NO_MONEY','END_RECORD','NO_END_TIME',
  'NOT_COACH','UNKNOWN','INVITE','MULTI','CREDITS',
  'OK_PAID','OK_FREE','OK_ENDED','OK_PKG_AFTER','OK_SINGLE_SUB']) t;
insert into auth.users(id, email) select k, 'recon-k-'||lower(tag)||'@local' from fx
  union all select c, 'recon-c-'||lower(tag)||'@local' from fx on conflict do nothing;
update public.user_profiles set role = 'coach' where id in (select k from fx where tag <> 'NOT_COACH');
-- relationships (service path)
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
select k, c, case when tag in ('ENDED_LIVE','END_RECORD','NO_END_TIME','OK_ENDED','INVITE') then 'active'
                  when tag = 'UNKNOWN' then 'active' else 'active' end, 'client'
  from fx where tag not in ('NO_REL','CREDITS');
update public.coach_client_relationships set status = 'cancelled', cancelled_at = now(), cancelled_by = 'client'
 where coach_id in (select k from fx where tag in ('ENDED_LIVE','OK_ENDED','INVITE','NO_END_TIME'));
alter table public.coach_client_relationships disable trigger user;   -- legacy shape (A-7)
update public.coach_client_relationships set cancelled_at = null
 where coach_id in (select k from fx where tag = 'NO_END_TIME');
alter table public.coach_client_relationships enable trigger user;
update public.coach_client_relationships set status = 'suspended' where coach_id = (select k from fx where tag='SUSP_LIVE');
update public.coach_client_relationships set cancelled_at = now() - interval '1 day', cancelled_by = 'client'
 where coach_id = (select k from fx where tag = 'END_RECORD');
-- an unknown status (needs the transition trigger bypassed: legacy shape)
-- Phase 5 integration: 243 adds coach_client_relationships_status_check_243 NOT VALID -- it never
-- touches rows that already exist, but refuses new writes. This fixture models such a pre-existing
-- legacy row, so it removes the check, writes the row, and restores the check exactly as it was
-- (same definition, still NOT VALID). The detector's own assertions are unchanged.
do $$
declare v_def text;
begin
  select pg_get_constraintdef(oid) into v_def from pg_constraint
   where conrelid = 'public.coach_client_relationships'::regclass
     and conname = 'coach_client_relationships_status_check_243';
  if v_def is not null then
    alter table public.coach_client_relationships drop constraint coach_client_relationships_status_check_243;
  end if;
  alter table public.coach_client_relationships disable trigger user;
  update public.coach_client_relationships set status = 'Cancelled ' where coach_id = (select k from fx where tag='UNKNOWN');
  alter table public.coach_client_relationships enable trigger user;
  if v_def is not null then
    execute 'alter table public.coach_client_relationships add constraint coach_client_relationships_status_check_243 ' || v_def;
  end if;
end $$;
-- the multi-active client: MULTI's client also active with OK_FREE's coach
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
values ((select k from fx where tag='OK_FREE'), (select c from fx where tag='MULTI'), 'active', 'client');
-- an accepted invite linked to the (since ended) INVITE row
insert into public.coach_invites(id, coach_id, invitee_email, token, status, accepted_at)
values (md5('recon-inv')::uuid, (select k from fx where tag='INVITE'), 'recon-c-invite@local', 'tok-recon', 'accepted', now());
update public.coach_client_relationships set invite_id = md5('recon-inv')::uuid where coach_id = (select k from fx where tag='INVITE');
-- subscriptions
insert into public.subscriptions(user_id, coach_id, kind, status, created_at)
select c, k, kd, st, now() - (ago || ' days')::interval from fx join (values
  ('TWO_LIVE','coach','active','30'), ('TWO_LIVE','package_monthly','active','5'),
  ('ENDED_LIVE','coach','active','30'),
  ('SUSP_LIVE','coach','past_due','30'),
  ('NO_REL','package_monthly','trialing','3'),
  ('SUB_ENDED','coach','canceled','60'),
  ('OK_PAID','coach','active','30'),
  ('OK_ENDED','coach','canceled','60'),
  ('OK_PKG_AFTER','coach','canceled','60'),
  ('OK_SINGLE_SUB','coach','active','10'), ('OK_SINGLE_SUB','self_guided','active','10')
) v(tag, kd, st, ago) using (tag);
-- a one-time paid package after the subscription ended explains an active row
insert into public.payments(user_id, coach_id, kind, status, amount_cents, created_at)
select c, k, 'package', 'paid', 1000, now() - interval '10 days' from fx where tag = 'OK_PKG_AFTER';
-- the PAID_NO_MONEY row: activated on the service path ('system'), no money trail at all.
--   (every service-path insert above is 'system' too: OK rows carry a subscription or a payment.)
-- credits for a pair with no relationship
insert into public.client_session_credits(client_id, coach_id, sessions_total, sessions_used)
select c, k, 4, 1 from fx where tag = 'CREDITS';
-- the self-relationship (legacy shape; 113's INSERT policy forbids it for parties)
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
select k, k, 'active', 'client' from fx where tag = 'OK_FREE' and false;  -- see SELF below
insert into auth.users(id, email) values (md5('recon-self')::uuid, 'recon-self@local') on conflict do nothing;
update public.user_profiles set role = 'coach' where id = md5('recon-self')::uuid;
-- Phase 5 integration: 221 adds coach_client_relationships_two_parties NOT VALID (existing rows are
-- untouched; new writes are refused). The self-row is a pre-existing legacy row, so it is written
-- with the check removed and the check is restored with its own definition, still NOT VALID.
do $$
declare v_def text;
begin
  select pg_get_constraintdef(oid) into v_def from pg_constraint
   where conrelid = 'public.coach_client_relationships'::regclass
     and conname = 'coach_client_relationships_two_parties';
  if v_def is not null then
    alter table public.coach_client_relationships drop constraint coach_client_relationships_two_parties;
  end if;
  insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
  values (md5('recon-self')::uuid, md5('recon-self')::uuid, 'active', 'client');
  if v_def is not null then
    execute 'alter table public.coach_client_relationships add constraint coach_client_relationships_two_parties ' || v_def;
  end if;
end $$;
insert into public.subscriptions(user_id, coach_id, kind, status) values (md5('recon-self')::uuid, md5('recon-self')::uuid, 'coach', 'active');
create table public._recon_fx as select * from fx;
commit;
