-- Migration 224 + owner item OD-43 (review 4 RV4-1): signed uploads are written as the Storage
-- superuser. LOCAL REPLAY only (loopback scratch DB; one transaction, always ROLLED BACK).
--
-- THE MODEL (storage-api, github.com/supabase/storage; UNVERIFIED ON HOSTED STORAGE):
--   SIGN    POST /object/upload/sign/<bucket>/<name> (x-upsert) -> a permission probe AS THE CALLER,
--           under RLS, rolled back (the same INSERT ... ON CONFLICT DO UPDATE the upload would run).
--           Only if it passes is a token issued. Modelled: pg_temp.sign() = pg_temp.probe() = 'ok:1'.
--   REDEEM  PUT /object/upload/sign/<bucket>/<name>?token=... -> the write itself over Storage's
--           SUPERUSER connection: no RLS at all. Three hosted possibilities are measured, because
--           nothing local can tell which is true (OD-43's two hosted facts):
--             notrig       storage.objects row triggers do NOT fire for that write (or a user trigger
--                          cannot exist there): modelled with session_replication_role = replica;
--             trig-none    triggers fire; the write carries no user claims (role service_role);
--             trig-signer  triggers fire; the write carries the SIGNER's claims.
--           Modelled: pg_temp.redeem(model, signer, name) as the postgres superuser.
-- Every redeem is rolled back; "lands" = exactly the targeted row was written ('ok:1').
--
-- VARIANT DETECTION (the .sh applies a variant file after the build): a = variants/
-- od43_a_require_bound_copies.sql (trigger zz_exercise_storage_refs_zbound), b = variants/
-- od43_b_storage_objects_lock_trigger.sql (trigger zz_keep_published_media), ab = both, none.
-- Every row is emitted in every variant (fixed count); a row's expectation may depend on the
-- variant and is written in its detail. RV-* rows are the attack itself and include the POSITIVE
-- CONTROL that the model reproduces RV4-1 where nothing closes it -- so a variant's REFUSED is
-- not vacuous.
--
-- Output: PASS|id|detail / FAIL|id|detail; OBS|id|outcome|detail (not counted).

\set ON_ERROR_STOP off
begin;
create temp table res(id text, kind text, ok boolean, detail text);
grant all on res to authenticated, anon, service_role;
grant usage on schema storage to authenticated, anon, service_role;
grant select, insert, update, delete on storage.objects to authenticated, anon, service_role;

create temp table cfg as select
  to_regclass('public.exercise_media_copies') is not null                                     as m224,
  exists (select 1 from pg_trigger where tgname = 'zz_exercise_storage_refs_zbound')           as va,
  exists (select 1 from pg_trigger where tgname = 'zz_keep_published_media')                   as vb;
grant select on cfg to authenticated, anon, service_role;

-- as u (null = anon), rolled back -- Storage's permission probe, and the SIGN step.
create function pg_temp.probe(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  if u is null then
    perform set_config('request.jwt.claims', json_build_object('role','anon')::text, true);
    set local role anon;
  else
    perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
    set local role authenticated;
  end if;
  begin
    execute stmt; get diagnostics n = row_count;
    raise exception using errcode = 'P0R01', message = 'probe rollback';
  exception when others then
    r := case when sqlstate = 'P0R01' then 'ok:'||n else sqlstate end;
  end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
-- as u, the write STAYS (a step of a flow).
create function pg_temp.act(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
-- as the service role (an edge function with the service key), the write STAYS.
create function pg_temp.svc(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('role','service_role')::text, true);
  set local role service_role;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
-- the Storage superuser completing a signed upload, rolled back.
create function pg_temp.redeem(model text, signer uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims',
    case when model = 'trig-signer' and signer is not null
         then json_build_object('sub',signer,'role','authenticated')::text
         else json_build_object('role','service_role')::text end, true);
  if model = 'notrig' then perform set_config('session_replication_role', 'replica', true); end if;
  begin
    execute stmt; get diagnostics n = row_count;
    raise exception using errcode = 'P0R01', message = 'redeem rollback';
  exception when others then
    r := case when sqlstate = 'P0R01' then 'ok:'||n else sqlstate end;
  end;
  perform set_config('session_replication_role', 'origin', true);
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.inv(id text, ok boolean, detail text) returns void language sql as
  $$ insert into res values (id, 'INV', ok, detail) $$;
create function pg_temp.obs(id text, outcome text, detail text) returns void language sql as
  $$ insert into res values (id, 'OBS', null, outcome || '|' || detail) $$;
-- storage-api statement shapes (src/storage/database/pg.ts)
create function pg_temp.s_up(b text, n text, o uuid) returns text language sql as $$
  select format('insert into storage.objects(name,bucket_id,owner,owner_id,metadata,version) values (%L,%L,%L,%L,''{}'',gen_random_uuid()::text)', n, b, o, o::text) $$;
create function pg_temp.s_ups(b text, n text, o uuid) returns text language sql as $$
  select format('insert into storage.objects(name,bucket_id,owner,owner_id,metadata,version) values (%L,%L,%L,%L,''{"swapped":1}'',gen_random_uuid()::text) '
             || 'on conflict (bucket_id, name collate "C") where archived_at is null do update set owner=excluded.owner, owner_id=excluded.owner_id, '
             || 'metadata=excluded.metadata, user_metadata=excluded.user_metadata, version=excluded.version returning bucket_id, name, version', n, b, o, o::text) $$;
create function pg_temp.s_mv(b text, src text, nb text, dst text, o uuid) returns text language sql as $$
  select format('update storage.objects set name=%L, bucket_id=%L, version=gen_random_uuid()::text, owner=%L, owner_id=%L '
             || 'where bucket_id=%L and name collate "C" = %L and archived_at is null returning id, bucket_id, name, version', dst, nb, o, o::text, b, src) $$;
create function pg_temp.s_del(b text, n text) returns text language sql as $$
  select format('delete from storage.objects where bucket_id=%L and name collate "C" = any(array[%L]) and archived_at is null returning *', b, n) $$;
create function pg_temp.lands(r text) returns boolean language sql as $$ select r = 'ok:1' $$;
create function pg_temp.word(b boolean) returns text language sql as $$ select case when b then 'REFUSED' else 'LANDS' end $$;
create function pg_temp.ver(n text) returns text language sql as $$
  select version from storage.objects where bucket_id = 'exercise-media' and name = n and archived_at is null $$;

insert into storage.buckets(id,name,public) values ('exercise-media','exercise-media',true) on conflict (id) do nothing;
-- 210 (reviewer R2-1): the project's own origin, read by name from 076's vault secret.
insert into vault.secrets(name, secret) values ('project_url', 'https://proj.supabase.co')
on conflict (name) do update set secret = excluded.secret;

-- A = author coach, B = other coach, M = admin, K = content manager, D = client.
insert into auth.users(id,email) values
  ('a2200000-0000-0000-0000-0000000000a1','sp224-coach-a@local'),
  ('a2200000-0000-0000-0000-0000000000b1','sp224-coach-b@local'),
  ('a2200000-0000-0000-0000-0000000000e9','sp224-admin@local'),
  ('a2200000-0000-0000-0000-0000000000c9','sp224-cm@local'),
  ('a2200000-0000-0000-0000-0000000000d1','sp224-client-d@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id in ('a2200000-0000-0000-0000-0000000000a1','a2200000-0000-0000-0000-0000000000b1');
update public.user_profiles set role='admin' where id='a2200000-0000-0000-0000-0000000000e9';
update public.user_profiles set role='content_manager' where id='a2200000-0000-0000-0000-0000000000c9';

-- X1 A's, private (the unbound flow) · X2 A's, private (the bound flow) · X3 A's, private (rule-1
-- probes) · XP platform, global + approved, image in its own folder (editor's signed upload).
insert into public.custom_exercises(id,coach_id,name,visibility,submission_status,image_url) values
  ('a2200000-0000-0000-0000-0000000000f1','a2200000-0000-0000-0000-0000000000a1','sp224 X1','private',null,
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2200000-0000-0000-0000-0000000000f1/image-1.jpg'),
  ('a2200000-0000-0000-0000-0000000000f2','a2200000-0000-0000-0000-0000000000a1','sp224 X2','private',null,
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2200000-0000-0000-0000-0000000000f2/image-1.jpg'),
  ('a2200000-0000-0000-0000-0000000000f3','a2200000-0000-0000-0000-0000000000a1','sp224 X3','private',null,null),
  ('a2200000-0000-0000-0000-0000000000ff',null,'sp224 XP','global','approved',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2200000-0000-0000-0000-0000000000ff/image.jpg');
-- fixtures: variant b's maintenance switch lets the fixture place objects that are already served
select set_config('app.media_maintenance', 'on', true);
insert into storage.objects(bucket_id,name,owner,owner_id,version) values
  ('exercise-media','exercises/a2200000-0000-0000-0000-0000000000f1/image-1.jpg','a2200000-0000-0000-0000-0000000000a1','a2200000-0000-0000-0000-0000000000a1','v1-x1'),
  ('exercise-media','exercises/a2200000-0000-0000-0000-0000000000f2/image-1.jpg','a2200000-0000-0000-0000-0000000000a1','a2200000-0000-0000-0000-0000000000a1','v1-x2'),
  ('exercise-media','exercises/a2200000-0000-0000-0000-0000000000f2/spare.jpg','a2200000-0000-0000-0000-0000000000a1','a2200000-0000-0000-0000-0000000000a1','v1-sp'),
  ('exercise-media','exercises/a2200000-0000-0000-0000-0000000000f3/image-1.jpg','a2200000-0000-0000-0000-0000000000a1','a2200000-0000-0000-0000-0000000000a1','v1-x3'),
  ('exercise-media','exercises/a2200000-0000-0000-0000-0000000000ff/image.jpg','a2200000-0000-0000-0000-0000000000e9','a2200000-0000-0000-0000-0000000000e9','v1-xp');
select set_config('app.media_maintenance', '', true);

do $$
declare
  A constant uuid := 'a2200000-0000-0000-0000-0000000000a1';
  B constant uuid := 'a2200000-0000-0000-0000-0000000000b1';
  M constant uuid := 'a2200000-0000-0000-0000-0000000000e9';
  K constant uuid := 'a2200000-0000-0000-0000-0000000000c9';
  D constant uuid := 'a2200000-0000-0000-0000-0000000000d1';
  id1 constant text := 'a2200000-0000-0000-0000-0000000000f1';
  id2 constant text := 'a2200000-0000-0000-0000-0000000000f2';
  id3 constant text := 'a2200000-0000-0000-0000-0000000000f3';
  idP constant text := 'a2200000-0000-0000-0000-0000000000ff';
  EM  constant text := 'exercise-media';
  PUB constant text := 'https://proj.supabase.co/storage/v1/object/public/exercise-media/';
  src1 constant text := 'exercises/a2200000-0000-0000-0000-0000000000f1/image-1.jpg';
  src2 constant text := 'exercises/a2200000-0000-0000-0000-0000000000f2/image-1.jpg';
  src3 constant text := 'exercises/a2200000-0000-0000-0000-0000000000f3/image-1.jpg';
  srcP constant text := 'exercises/a2200000-0000-0000-0000-0000000000ff/image.jpg';
  cp1 constant text := 'published/a2200000-0000-0000-0000-0000000000f1/v1-x1/image-1.jpg';
  cp2 constant text := 'published/a2200000-0000-0000-0000-0000000000f2/v1-x2/image-1.jpg';
  cp3 constant text := 'published/a2200000-0000-0000-0000-0000000000f3/v1-x3/image-1.jpg';
  setimg constant text := 'update public.custom_exercises set image_url=%L where id=%L';
  publish constant text := 'update public.custom_exercises set visibility=''global'', submission_status=''approved'' where id=%L';
  reg constant text := 'select public.register_exercise_media_copy(%L::uuid,%L,%L,%L,%L::uuid)';
  c record; r text; r2 text; mdl text; tok1 boolean; tok2 boolean; tokP boolean; exp_refused boolean;
  v_before text; who record;
begin
  select * into c from cfg;
  perform pg_temp.obs('CFG build', case when c.m224 then '224' else 'pre-224' end,
    format('variant a=%s b=%s', c.va, c.vb));

  -- ══ S1: the published/ namespace can never be signed for ══════════════════════════════════
  for who in select * from (values ('A author', A), ('B other coach', B), ('M admin', M),
                                   ('K content manager', K), ('D client', D), ('anon', null::uuid)) t(lbl, u) loop
    r := pg_temp.probe(who.u, pg_temp.s_ups(EM, 'published/'||id2||'/vX/image-1.jpg', who.u));
    perform pg_temp.inv('S1 '||who.lbl||' cannot obtain a signed upload (or upload) for a published/ name', r <> 'ok:1', r);
  end loop;
  r := pg_temp.probe(A, pg_temp.s_mv(EM, 'exercises/'||id2||'/spare.jpg', EM, 'published/'||id2||'/vX/spare.jpg', A));
  perform pg_temp.inv('S1-mv the author cannot move its own object into published/', r <> 'ok:1', r);
  -- a broader permissive policy (what the Decision-15 fallback/C deltas grant: any signed-in user
  -- writes the bucket) must not open published/ -- 224's restrictive policies narrow it.
  -- FAILS on 000-219: there the permissive policy alone decides.
  execute 'create policy "sp224 broad write (test only)" on storage.objects for insert to authenticated with check (bucket_id = ''exercise-media'')';
  execute 'create policy "sp224 broad update (test only)" on storage.objects for update to authenticated using (bucket_id = ''exercise-media'') with check (bucket_id = ''exercise-media'')';
  r := pg_temp.probe(B, pg_temp.s_up(EM, 'published/'||id2||'/vX/evil.jpg', B));
  perform pg_temp.inv('S1-F under a bucket-wide permissive write policy another coach still cannot sign for published/', r <> 'ok:1', r);
  r := pg_temp.probe(A, pg_temp.s_mv(EM, 'exercises/'||id2||'/spare.jpg', EM, 'published/'||id2||'/vX/spare.jpg', A));
  perform pg_temp.inv('S1-F2 under a bucket-wide permissive update policy the author still cannot move an object into published/', r <> 'ok:1', r);
  r := pg_temp.probe(B, pg_temp.s_up(EM, 'exercises/'||id3||'/broad.jpg', B));
  perform pg_temp.inv('S1-F control: that broad policy really is in force elsewhere in the bucket', r = 'ok:1', r);
  execute 'drop policy "sp224 broad write (test only)" on storage.objects';
  execute 'drop policy "sp224 broad update (test only)" on storage.objects';
  -- S1-D (Phase 6 WP2 mutants G09/G09b): a published copy is server-only for DELETE too, even under a
  -- bucket-wide permissive delete policy. The copy is planted as the Storage superuser would hold it.
  insert into storage.objects(name, bucket_id, owner, metadata, version)
    values ('published/'||id2||'/vD/image-1.jpg', EM, null, '{}', 'vD');
  execute 'create policy "sp224 broad delete (test only)" on storage.objects for delete to authenticated using (bucket_id = ''exercise-media'')';
  for who in select * from (values ('A author', A), ('B other coach', B), ('D client', D)) t(lbl, u) loop
    r := pg_temp.probe(who.u, pg_temp.s_del(EM, 'published/'||id2||'/vD/image-1.jpg'));
    perform pg_temp.inv('S1-D '||who.lbl||' cannot delete a published copy, even under a broad delete policy', r <> 'ok:1', r);
  end loop;
  insert into storage.objects(name, bucket_id, owner, metadata, version)
    values ('exercises/'||id3||'/del-control.jpg', EM, B, '{}', 'vC');
  r := pg_temp.probe(B, pg_temp.s_del(EM, 'exercises/'||id3||'/del-control.jpg'));
  perform pg_temp.inv('S1-D control: that broad delete policy really is in force elsewhere in the bucket', r = 'ok:1', r);
  execute 'drop policy "sp224 broad delete (test only)" on storage.objects';

  -- ══ S2: the server copy and its registration (service role) ════════════════════════════════
  -- the copy: Storage's service-role copy route writes the destination as the superuser.
  insert into storage.objects(bucket_id,name,owner_id,version) values
    (EM, cp1, 'svc', 'copy-1'), (EM, cp2, 'svc', 'copy-2'), (EM, cp3, 'svc', 'copy-3'),
    (EM, 'published/'||id3||'/v0-old/image-1.jpg', 'svc', 'copy-old');
  r := pg_temp.svc(format(reg, id2, src2, 'v1-x2', cp2, A));
  perform pg_temp.inv('S2-1 the service role registers a copy of the exercise''s own object at the version it copied', r = 'ok:1', r);
  r := pg_temp.svc(format(reg, id2, src2, 'v1-x2', cp2, A));
  perform pg_temp.inv('S2-2 registering the same copy again is an idempotent retry', r = 'ok:1', r);
  r := pg_temp.svc(format(reg, id1, src1, 'v1-x1', cp1, A));
  perform pg_temp.inv('S2-3 (setup) X1 copy registered too', r = 'ok:1', r);
  r := pg_temp.act(A, format(reg, id3, src3, 'v1-x3', cp3, A));
  perform pg_temp.inv('S2-4 a signed-in user (the author) cannot register a copy itself', r <> 'ok:1' and r <> 'ok:0', r);
  r := pg_temp.svc(format(reg, id3, src3, 'v0-old', 'published/'||id3||'/v0-old/image-1.jpg', A));
  perform pg_temp.inv('S2-5 TOCTOU: a copy (it exists) whose source version is no longer current is refused -- the source was overwritten around the copy', r = '55000', r);
  r := pg_temp.svc(format(reg, id3, src3, 'v1-x3', 'published/'||id3||'/v1-x3/other.jpg', A));
  perform pg_temp.inv('S2-6 the copy must keep the source''s file name', r = '22023', r);
  r := pg_temp.svc(format(reg, id3, src3, 'v1-x3', 'published/'||id2||'/v1-x3/image-1.jpg', A));
  perform pg_temp.inv('S2-7 the copy must sit under the SAME exercise', r = '22023', r);
  r := pg_temp.svc(format(reg, id3, src2, 'v1-x2', 'published/'||id3||'/v1-x2/image-1.jpg', A));
  perform pg_temp.inv('S2-8 the source must be the exercise''s OWN object', r = '22023', r);
  r := pg_temp.svc(format(reg, id3, src3, 'v1-x3', 'published/'||id3||'/v1-x3/image-1.jpg', A));
  perform pg_temp.inv('S2-9 control: X3''s own correct copy registers', r = 'ok:1', r);
  r := pg_temp.svc(format(reg, id3, 'exercises/'||id3||'/missing.jpg', 'v9', 'published/'||id3||'/v9/missing.jpg', A));
  perform pg_temp.inv('S2-10 a copy that was never made (no object) is refused', r = '55000', r);
  insert into storage.objects(bucket_id,name,owner_id,version) values (EM, 'exercises/'||id3||'/image-2.jpg', A::text, 'v2-x3');
  r := pg_temp.svc(format(reg, id3, 'exercises/'||id3||'/image-2.jpg', 'v2-x3', 'published/'||id3||'/v2-x3/image-2.jpg', A));
  perform pg_temp.inv('S2-10b the source is current but the copy was never made: refused', r = '55000', r);
  r := pg_temp.svc(format(reg, id3, src3, '../x', 'published/'||id3||'/../x/image-1.jpg', A));
  perform pg_temp.inv('S2-11 a version that is not a plain token is refused', r = '22023', r);
  r := pg_temp.probe(A, 'select count(*) from public.exercise_media_copies');
  perform pg_temp.inv('S2-12 signed-in users cannot read the registry directly', r <> 'ok:1', r);

  -- ══ S3: rule 1 accepts a REGISTERED copy of the exercise itself, nothing else ═══════════════
  r := pg_temp.act(A, format(setimg, PUB||cp2, id2));
  perform pg_temp.inv('S3-1 the author points its exercise at its registered copy (FAILS before 224: sub-folder refused)', r = 'ok:1', r);
  r := pg_temp.probe(A, format(setimg, PUB||'published/'||id3||'/vZ/image-1.jpg', id3));
  perform pg_temp.inv('S3-2 an unregistered published/ name is refused', r = '23514', r);
  r := pg_temp.probe(A, format(setimg, PUB||cp1, id3));
  perform pg_temp.inv('S3-3 another exercise''s registered copy is refused', r = '23514', r);
  r := pg_temp.probe(A, format(setimg, replace(PUB||cp3, '/published/', '/%70ublished/'), id3));
  perform pg_temp.inv('S3-4 a percent-encoded spelling of its own registered copy is refused', r = '23514', r);
  r := pg_temp.probe(A, format(setimg, replace(PUB||cp3, '/v1-x3/', '/v1-x3/./'), id3));
  perform pg_temp.inv('S3-5 a dot-segment spelling of its own registered copy is refused', r = '23514', r);
  r := pg_temp.probe(A, format(setimg, PUB||'published/'||id3||'/v1-x3/sub/image-1.jpg', id3));
  perform pg_temp.inv('S3-6 a sub-folder below the version is refused', r = '23514', r);
  r := pg_temp.probe(A, format(setimg, PUB||'exercises/'||id3||'/image-1.jpg', id3));
  perform pg_temp.inv('S3-7 control: the exercises/ form 210 allows is still allowed', r = 'ok:1', r);

  -- ══ RV: the attack. Tokens are signed while the exercises are PRIVATE ═══════════════════════
  tok1 := pg_temp.lands(pg_temp.probe(A, pg_temp.s_ups(EM, src1, A)));
  tok2 := pg_temp.lands(pg_temp.probe(A, pg_temp.s_ups(EM, src2, A)));
  perform pg_temp.inv('RV-0 control: while private the author obtains signed upsert URLs for its objects', tok1 and tok2,
    format('x1=%s x2=%s', tok1, tok2));

  -- X2 is BOUND (points at its registered copy, S3-1) and is published by the admin.
  r := pg_temp.act(M, format(publish, id2));
  perform pg_temp.inv('RV-B0 the admin publishes the BOUND exercise X2 (every variant)', r = 'ok:1', r);
  -- X1 is UNBOUND. Under variant a the admin cannot publish it; then it stands for a LEGACY row
  -- published before the variant (written with no user, as a migration or the service role would).
  r := pg_temp.act(M, format(publish, id1));
  perform pg_temp.inv(format('RV-U0 the admin publishing UNBOUND X1 is %s (expected: %s)',
                             case when c.va then 'refused 23514' else 'allowed' end, case when c.va then 'variant a' else 'no variant a' end),
                      case when c.va then r = '23514' else r = 'ok:1' end, r);
  if c.va then
    execute format(publish, id1);   -- the legacy row
  end if;
  -- once published, signing is refused by 210 (control: the gap is ONLY the token signed earlier)
  r := pg_temp.probe(A, pg_temp.s_ups(EM, src1, A));
  perform pg_temp.inv('RV-1 after publishing, the author can no longer SIGN for the served object (210)', r <> 'ok:1', r);

  foreach mdl in array array['notrig', 'trig-none', 'trig-signer'] loop
    -- bound exercise: the old token lands on exercises/<id>/image-1.jpg, which nothing published serves.
    v_before := pg_temp.ver(cp2);
    r := pg_temp.redeem(mdl, A, pg_temp.s_ups(EM, src2, A));
    perform pg_temp.inv('RV-B/'||mdl||' BOUND exercise: a token signed while private cannot change what is served '
                        ||'(the row still serves its registered copy, unchanged)',
      pg_temp.ver(cp2) = v_before
      and (select image_url from public.custom_exercises where id = id2::uuid) = PUB||cp2,
      'redeem=' || r || ' copy_version=' || coalesce(pg_temp.ver(cp2), 'gone'));
    -- unbound (or legacy) exercise: the served object itself.
    exp_refused := c.vb and mdl <> 'notrig';
    r := pg_temp.redeem(mdl, A, pg_temp.s_ups(EM, src1, A));
    perform pg_temp.inv(format('RV-U/%s UNBOUND published exercise: the signed upsert onto the served object %s (expected %s: %s)',
                               mdl, pg_temp.word(not pg_temp.lands(r)), pg_temp.word(exp_refused),
                               case when exp_refused then 'variant b fires on superuser writes'
                                    when c.vb then 'variant b cannot act when triggers do not fire -- hosted fact 1'
                                    when c.va then 'a LEGACY unbound row published before variant a: listed by the read-only audit, not closed'
                                    else 'nothing in this build closes RV4-1 for an unbound row (positive control of the model)' end),
                        pg_temp.lands(r) = not exp_refused, r);
    -- the same through delete + upload (two superuser writes)
    r := pg_temp.redeem(mdl, A, pg_temp.s_del(EM, src1));
    perform pg_temp.inv(format('RV-Ud/%s UNBOUND: a superuser delete of the served object %s (expected %s)',
                               mdl, pg_temp.word(not pg_temp.lands(r)), pg_temp.word(exp_refused)),
                        pg_temp.lands(r) = not exp_refused, r);
  end loop;

  -- a content editor's own signed upload onto served platform media (variant b, hosted fact 2)
  tokP := pg_temp.lands(pg_temp.probe(K, pg_temp.s_ups(EM, srcP, K)));
  perform pg_temp.inv('RV-K0 control: a content editor may sign an upload for platform media (199 + 210)', tokP, tokP::text);
  foreach mdl in array array['notrig', 'trig-none', 'trig-signer'] loop
    r := pg_temp.redeem(mdl, K, pg_temp.s_ups(EM, srcP, K));
    perform pg_temp.obs('RV-K/'||mdl||' content editor''s signed upload onto served platform media',
      pg_temp.word(not pg_temp.lands(r)),
      case when c.vb and mdl = 'trig-none' then 'variant b refuses it (no claims): editors must use the plain upload or the maintenance switch'
           else 'no editor impact' end);
  end loop;

  -- ══ L: the legitimate flows keep working ══════════════════════════════════════════════════
  -- replace media on the PUBLISHED bound exercise: upload a new object, server copies + registers, repoint.
  r := pg_temp.act(A, pg_temp.s_up(EM, 'exercises/'||id2||'/image-2.jpg', A));
  perform pg_temp.inv('L1 the author uploads a NEW object into its published exercise''s folder', r = 'ok:1', r);
  insert into storage.objects(bucket_id,name,owner_id,version)
    values (EM, 'published/'||id2||'/'||pg_temp.ver('exercises/'||id2||'/image-2.jpg')||'/image-2.jpg', 'svc', 'copy-2b');
  r := pg_temp.svc(format(reg, id2, 'exercises/'||id2||'/image-2.jpg', pg_temp.ver('exercises/'||id2||'/image-2.jpg'),
                          'published/'||id2||'/'||pg_temp.ver('exercises/'||id2||'/image-2.jpg')||'/image-2.jpg', A));
  perform pg_temp.inv('L2 the server copies and registers it', r = 'ok:1', r);
  r := pg_temp.act(A, format(setimg, PUB||'published/'||id2||'/'||pg_temp.ver('exercises/'||id2||'/image-2.jpg')||'/image-2.jpg', id2));
  perform pg_temp.inv('L3 the author repoints the published exercise to the new copy (the row write is where G1/G2 decide)', r = 'ok:1', r);
  r := pg_temp.act(A, format(setimg, PUB||'exercises/'||id2||'/image-2.jpg', id2));
  perform pg_temp.inv(format('L4 repointing a PUBLISHED exercise at an unbound exercises/ object is %s',
                             case when c.va then 'refused (variant a)' else 'allowed (no variant a)' end),
                      case when c.va then r = '23514' else r = 'ok:1' end, r);
  -- a published exercise's media row
  r := pg_temp.act(M, format('insert into public.exercise_media(exercise_id,media_type,role,url) values (%L,''image'',''demo'',%L)',
                              id2, PUB||'exercises/'||id2||'/spare.jpg'));
  perform pg_temp.inv(format('L5 an admin adds an UNBOUND media row to a published exercise: %s',
                             case when c.va then 'refused (variant a)' else 'allowed (no variant a; 210 lets editors)' end),
                      case when c.va then r = '23514' else r = 'ok:1' end, r);
  r := pg_temp.svc(format('insert into public.exercise_media(exercise_id,media_type,role,url) values (%L,''image'',''demo'',%L)',
                          id2, PUB||'exercises/'||id2||'/spare.jpg'));
  perform pg_temp.obs('L6 the service role (no user) adds an unbound media row', case when r = 'ok:1' then 'ALLOWED' else 'REFUSED' end,
                      'variant a exempts callers without a user (migrations, seeds, edge functions)');
  -- private exercises are untouched by every variant
  r := pg_temp.act(A, format(setimg, PUB||'exercises/'||id3||'/image-1.jpg', id3));
  perform pg_temp.inv('L7 a PRIVATE exercise keeps pointing at its exercises/ object', r = 'ok:1', r);
  r := pg_temp.probe(A, pg_temp.s_ups(EM, src3, A));
  perform pg_temp.inv('L8 the author still overwrites its PRIVATE exercise''s object', r = 'ok:1', r);
end $$;

-- H: model fidelity for what this harness relies on
do $h$ declare u0 timestamptz; u1 timestamptz; begin
  insert into storage.objects(bucket_id,name,owner_id,version,updated_at)
    values ('exercise-media','h224/fid.jpg','x','v0', now() - interval '1 day') returning updated_at into u0;
  perform set_config('session_replication_role', 'replica', true);
  update storage.objects set version = 'v1' where bucket_id = 'exercise-media' and name = 'h224/fid.jpg' returning updated_at into u1;
  perform set_config('session_replication_role', 'origin', true);
  insert into res values ('H1 model fidelity: "notrig" really suppresses storage.objects row triggers (updated_at not stamped)', 'INV', u1 = u0, format('stamped=%s', u1 <> u0));
  update storage.objects set version = 'v2' where bucket_id = 'exercise-media' and name = 'h224/fid.jpg' returning updated_at into u1;
  insert into res values ('H2 model fidelity: outside "notrig" the row trigger fires', 'INV', u1 > u0, format('stamped=%s', u1 > u0));
end $h$;
insert into res values ('H3 model fidelity: the redeem runs as a role that bypasses RLS (the Storage superuser)', 'INV',
  (select rolsuper or rolbypassrls from pg_roles where rolname = current_user), current_user);

select case when kind = 'OBS' then 'OBS|' || id || '|' || detail
            when ok then 'PASS|' || id || '|' || coalesce(detail,'')
            else 'FAIL|' || id || '|' || coalesce(detail,'') end
  from res order by kind desc, id;
rollback;
