-- Migration 205 regression: published exercise media is bound to its record. LOCAL REPLAY only
-- (loopback scratch DB; one transaction, always ROLLED BACK).
--
-- Storage operations are issued the way Supabase Storage issues its permission probe -- as the
-- CALLER, under RLS, inside a transaction that is then rolled back (src/storage/uploader.ts
-- authorizeUpload -> testPermission; the real write follows as superuser only if the probe passed):
--   upload    INSERT INTO storage.objects (name, bucket_id, owner, owner_id, metadata, version)
--   upsert    the same + ON CONFLICT (bucket_id, name COLLATE "C") WHERE archived_at IS NULL
--             DO UPDATE SET owner, owner_id, metadata, user_metadata, version = EXCLUDED.*
--             RETURNING bucket_id, name, version     (src/storage/database/pg.ts writeCurrentVersion)
--   move      UPDATE ... SET name, bucket_id, version, owner, owner_id ... RETURNING ...
--   delete    DELETE ... WHERE bucket_id = $1 AND name COLLATE "C" = ANY($2) ... RETURNING *
-- A probe "succeeds" only when exactly the targeted row was written (RLS filters UPDATE/DELETE to
-- 0 rows silently; INSERT and the ON CONFLICT UPDATE raise 42501).
--
-- Output: PASS|id|detail / FAIL|id|detail (invariants: true under EVERY Decision-15 option and under
-- G1 and G2), and OBS|id|outcome|detail (variant-dependent, not counted). Every refusal has a
-- positive control by the same actor in the same build.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, kind text, ok boolean, detail text);
grant all on res to authenticated, anon;
grant usage on schema storage to authenticated, anon;
grant select, insert, update, delete on storage.objects to authenticated, anon;

-- run a statement as u (null = anon) and ROLL IT BACK, as Storage's permission probe does.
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
-- the same, but the write STAYS (a step of a flow).
create function pg_temp.act(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.sees(u uuid, q text) returns int language plpgsql as $$
declare n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute 'select count(*) from ' || q into n; exception when others then n := -1; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return n;
end $$;
create function pg_temp.inv(id text, ok boolean, detail text) returns void language sql as
  $$ insert into res values (id, 'INV', ok, detail) $$;
create function pg_temp.obs(id text, outcome text, detail text) returns void language sql as
  $$ insert into res values (id, 'OBS', null, outcome || '|' || detail) $$;
-- storage-api statement shapes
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
create function pg_temp.ok1(r text) returns boolean language sql as $$ select r = 'ok:1' $$;
create function pg_temp.refused(r text) returns boolean language sql as $$ select r is distinct from 'ok:1' and r not like 'ok:1%' $$;

insert into storage.buckets(id,name,public) values ('exercise-media','exercise-media',true),('coach-media','coach-media',true)
on conflict (id) do nothing;

-- A = author coach, B = other coach, M = admin, K = content manager, D = client (no coach).
insert into auth.users(id,email) values
  ('a2050000-0000-0000-0000-0000000000a1','sp205-coach-a@local'),
  ('a2050000-0000-0000-0000-0000000000b1','sp205-coach-b@local'),
  ('a2050000-0000-0000-0000-0000000000e9','sp205-admin@local'),
  ('a2050000-0000-0000-0000-0000000000c9','sp205-cm@local'),
  ('a2050000-0000-0000-0000-0000000000d1','sp205-client-d@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id in ('a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000b1');
update public.user_profiles set role='admin' where id='a2050000-0000-0000-0000-0000000000e9';
update public.user_profiles set role='content_manager' where id='a2050000-0000-0000-0000-0000000000c9';
do $ap$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $x$update public.coach_eligibility set status='approved' where coach_id in
    ('a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000b1')$x$; end if; end $ap$;

-- Exercises (inserted as the migration owner, as published rows already exist on a live project):
--   XG  A's, global + approved, image + uploaded video in its own folder (the PUB-1 target)
--   XD  A's, global + approved, image_url names an object that does not exist yet (dangling)
--   XQ  A's, global + PENDING (under review), image in its own folder
--   XA  A's, private, image in its own folder (control: the owner keeps full control)
--   XP  platform (coach_id null), global + approved, image in its own folder
--   XE  A's, global + approved, used for the edit -> re-review flow
--   XL  A's, private, LEGACY non-canonical reference (written with triggers off, as pre-205 data)
insert into public.custom_exercises(id,coach_id,name,visibility,submission_status,image_url,video_variants) values
  ('a2050000-0000-0000-0000-00000000a0a9','a2050000-0000-0000-0000-0000000000a1','sp205 XG','global','approved',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0a9/image.jpg',
   '[{"url":"https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0a9/video_tutorial.mp4","label":"Tutorial","type":"upload"},{"url":"https://www.youtube.com/watch?v=abc","label":"Beginner","type":"youtube"}]'),
  ('a2050000-0000-0000-0000-00000000a0d0','a2050000-0000-0000-0000-0000000000a1','sp205 XD','global','approved',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0d0/later.jpg','[]'),
  ('a2050000-0000-0000-0000-00000000a0e0','a2050000-0000-0000-0000-0000000000a1','sp205 XQ','global','pending',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0e0/image.jpg','[]'),
  ('a2050000-0000-0000-0000-00000000a0aa','a2050000-0000-0000-0000-0000000000a1','sp205 XA','private',null,
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0aa/image.jpg','[]'),
  ('a2050000-0000-0000-0000-00000000a0ff',null,'sp205 XP','global','approved',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0ff/image.jpg','[]'),
  ('a2050000-0000-0000-0000-00000000a0e1','a2050000-0000-0000-0000-0000000000a1','sp205 XE','global','approved',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0e1/image.jpg','[]');
set local session_replication_role = replica;
insert into public.custom_exercises(id,coach_id,name,visibility,submission_status,image_url) values
  ('a2050000-0000-0000-0000-00000000a01e','a2050000-0000-0000-0000-0000000000a1','sp205 XL legacy','private',null,
   'https://proj.supabase.co/storage/v1/object/public/coach-media/coach-transformations/a2050000-0000-0000-0000-0000000000a1/1.jpg');
set local session_replication_role = origin;
insert into storage.objects(bucket_id,name,owner,owner_id,version) values
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0a9/image.jpg','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0a9/video_tutorial.mp4','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0a9/spare.jpg','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0e0/image.jpg','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0aa/image.jpg','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0ff/image.jpg','a2050000-0000-0000-0000-0000000000e9','a2050000-0000-0000-0000-0000000000e9','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0e1/image.jpg','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('exercise-media','exercises/a2050000-0000-0000-0000-00000000a0a9/child.mp4','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1'),
  ('coach-media','coach-transformations/a2050000-0000-0000-0000-0000000000a1/1.jpg','a2050000-0000-0000-0000-0000000000a1','a2050000-0000-0000-0000-0000000000a1','v1');
-- XG also serves a video only through an exercise_media row (written as the service role would).
insert into public.exercise_media(exercise_id,media_type,role,url) values
  ('a2050000-0000-0000-0000-00000000a0a9','video','demo',
   'https://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/a2050000-0000-0000-0000-00000000a0a9/child.mp4');

do $$
declare
  A constant uuid := 'a2050000-0000-0000-0000-0000000000a1';
  B constant uuid := 'a2050000-0000-0000-0000-0000000000b1';
  M constant uuid := 'a2050000-0000-0000-0000-0000000000e9';
  K constant uuid := 'a2050000-0000-0000-0000-0000000000c9';
  D constant uuid := 'a2050000-0000-0000-0000-0000000000d1';
  idG constant text := 'a2050000-0000-0000-0000-00000000a0a9';
  idD constant text := 'a2050000-0000-0000-0000-00000000a0d0';
  idQ constant text := 'a2050000-0000-0000-0000-00000000a0e0';
  idA constant text := 'a2050000-0000-0000-0000-00000000a0aa';
  idP constant text := 'a2050000-0000-0000-0000-00000000a0ff';
  idE constant text := 'a2050000-0000-0000-0000-00000000a0e1';
  idL constant text := 'a2050000-0000-0000-0000-00000000a01e';
  XG constant text := 'exercises/a2050000-0000-0000-0000-00000000a0a9/';
  XD constant text := 'exercises/a2050000-0000-0000-0000-00000000a0d0/';
  XQ constant text := 'exercises/a2050000-0000-0000-0000-00000000a0e0/';
  XA constant text := 'exercises/a2050000-0000-0000-0000-00000000a0aa/';
  XP constant text := 'exercises/a2050000-0000-0000-0000-00000000a0ff/';
  XE constant text := 'exercises/a2050000-0000-0000-0000-00000000a0e1/';
  PUB constant text := 'https://proj.supabase.co/storage/v1/object/public/exercise-media/';
  EM constant text := 'exercise-media';
  setimg constant text := 'update public.custom_exercises set image_url=%L where id=%L';
  r text; n int; s text; v text;
  refs text[]; labels text[]; i int;
begin
  -- ══ PUB-1: the object behind an APPROVED exercise, row untouched ═══════════════════════════
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XG||'image.jpg', A));
  perform pg_temp.inv('PUB-1a the author cannot overwrite (upsert) the image behind its approved exercise', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XG||'video_tutorial.mp4', A));
  perform pg_temp.inv('PUB-1b the author cannot overwrite an approved exercise''s uploaded video', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_del(EM, XG||'image.jpg'));
  perform pg_temp.inv('PUB-1c the author cannot delete the approved image (delete + re-upload swap)', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_mv(EM, XG||'image.jpg', EM, XG||'renamed.jpg', A));
  perform pg_temp.inv('PUB-1d the author cannot move the approved image away', pg_temp.refused(r), r);
  r := pg_temp.probe(A, format('update storage.objects set metadata=''{"x":1}'' where bucket_id=%L and name=%L', EM, XG||'image.jpg'));
  perform pg_temp.inv('PUB-1e the author cannot update the approved object''s row in place', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_up(EM, XD||'later.jpg', A));
  perform pg_temp.inv('PUB-1f the author cannot upload into a name its approved exercise points at (dangling, filled after approval)', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_mv(EM, XG||'spare.jpg', EM, XD||'later.jpg', A));
  perform pg_temp.inv('PUB-1g the author cannot move its own spare object onto a name an approved exercise points at', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XG||'child.mp4', A));
  perform pg_temp.inv('PUB-1m the author cannot overwrite a video its approved exercise serves through an exercise_media row', pg_temp.refused(r), r);
  -- outsiders, whatever 199 option is in force (the fallback lets any coach write any exercise folder)
  r := pg_temp.probe(B, pg_temp.s_ups(EM, XG||'image.jpg', B));
  perform pg_temp.inv('PUB-1h another coach cannot overwrite the image behind A''s approved exercise', pg_temp.refused(r), r);
  r := pg_temp.probe(D, pg_temp.s_ups(EM, XG||'image.jpg', D));
  perform pg_temp.inv('PUB-1i a client cannot overwrite it', pg_temp.refused(r), r);
  r := pg_temp.probe(null, pg_temp.s_ups(EM, XG||'image.jpg', null));
  perform pg_temp.inv('PUB-1j anon cannot overwrite it', pg_temp.refused(r), r);
  r := pg_temp.probe(B, pg_temp.s_ups(EM, XP||'image.jpg', B));
  perform pg_temp.inv('PUB-1k a coach cannot overwrite the image a PLATFORM exercise serves', pg_temp.refused(r), r);
  r := pg_temp.probe(B, pg_temp.s_del(EM, XP||'image.jpg'));
  perform pg_temp.inv('PUB-1l a coach cannot delete the image a PLATFORM exercise serves', pg_temp.refused(r), r);
  -- ══ PUB-2: during review ═══════════════════════════════════════════════════════════════════
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XQ||'image.jpg', A));
  perform pg_temp.inv('PUB-2a the author cannot swap the image of an exercise under review', pg_temp.refused(r), r);
  r := pg_temp.probe(A, pg_temp.s_del(EM, XQ||'image.jpg'));
  perform pg_temp.inv('PUB-2b the author cannot delete the image under review', pg_temp.refused(r), r);

  -- ══ controls: the same operations stay usable where nothing is published ═══════════════════
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XA||'image.jpg', A));
  perform pg_temp.inv('CTL-1 the owner overwrites (upsert) the referenced image of its PRIVATE exercise', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, pg_temp.s_up(EM, XA||'image-2.jpg', A));
  perform pg_temp.inv('CTL-2 the owner uploads a new object to its private exercise', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, pg_temp.s_del(EM, XA||'image.jpg'));
  perform pg_temp.inv('CTL-3 the owner deletes its private exercise''s image', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, pg_temp.s_up(EM, XG||'image-v2.jpg', A));
  perform pg_temp.inv('CTL-4 the author uploads a NEW (unreferenced) name into its approved exercise''s folder', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XG||'spare.jpg', A));
  perform pg_temp.inv('CTL-5 the author overwrites an UNREFERENCED object in its approved exercise''s folder', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, pg_temp.s_del(EM, XG||'spare.jpg'));
  perform pg_temp.inv('CTL-6 the author deletes an unreferenced object in its approved exercise''s folder', pg_temp.ok1(r), r);
  r := pg_temp.probe(M, pg_temp.s_ups(EM, XG||'image.jpg', M));
  perform pg_temp.inv('CTL-7 an admin (reviewer) replaces the image behind an approved exercise (moderation)', pg_temp.ok1(r), r);
  r := pg_temp.probe(M, pg_temp.s_del(EM, XG||'video_tutorial.mp4'));
  perform pg_temp.inv('CTL-8 an admin takes down a published video', pg_temp.ok1(r), r);
  r := pg_temp.probe(K, pg_temp.s_ups(EM, XP||'image.jpg', K));
  perform pg_temp.obs('OBS-K content manager replaces a platform exercise''s served image (Decision 15)', case when r='ok:1' then 'ALLOWED' else 'REFUSED' end, r);
  r := pg_temp.probe(B, pg_temp.s_up(EM, XG||'b-adds.jpg', B));
  perform pg_temp.obs('OBS-B another coach adds an unreferenced object to A''s approved folder (fallback only)', case when r='ok:1' then 'ALLOWED' else 'REFUSED' end, r);

  -- ══ XREF: a row may point only at canonical storage in its own folder ═══════════════════════
  refs := array[
    PUB||XA||'image.jpg',                                                     -- another exercise's folder (its own private one)
    'https://proj.supabase.co/storage/v1/object/public/coach-media/coach-transformations/'||A||'/1.jpg', -- own coach-media
    PUB||XG||'%69mage-v3.jpg',                                                -- %-escape the server decodes
    PUB||'exercises%2F'||idG||'%2Fimage-v3.jpg',                              -- escaped separators
    PUB||XG||'./image-v3.jpg',                                                -- dot segment
    PUB||XG||'../'||idA||'/image.jpg',                                        -- traversal into another folder
    'https://proj.supabase.co/STORAGE/v1/object/public/exercise-media/'||XG||'image-v3.jpg', -- other spelling
    'exercise-media/'||XA||'image.jpg',                                       -- bare path, other folder
    PUB||XG||'image-v3.jpg\..\x.jpg',                                         -- backslash (browsers read it as /)
    PUB||XG||'sub/image-v3.jpg',                                              -- sub-folder (not lockable by name)
    'https://proj.supabase.co/storage/v1/object/public/avatars/'||A||'/a.jpg' -- another bucket
  ];
  labels := array['other exercise folder','own coach-media','percent-escaped name','percent-escaped separators',
                  'dot segment','dot-dot traversal','upper-case STORAGE','bare path to another folder','backslash',
                  'sub-folder','avatars bucket'];
  for i in 1..array_length(refs,1) loop
    r := pg_temp.probe(A, format(setimg, refs[i], idG));
    perform pg_temp.inv('XREF-'||lpad(i::text,2,'0')||' the author cannot point its published exercise at: '||labels[i], pg_temp.refused(r), r);
  end loop;
  r := pg_temp.probe(A, format(setimg, PUB||XG||'image.jpg', idA));
  perform pg_temp.inv('XREF-12 nor its PRIVATE exercise at another exercise''s folder', pg_temp.refused(r), r);
  r := pg_temp.probe(A, format('insert into public.custom_exercises(coach_id,name,visibility,image_url) values (%L,''sp205 new'',''private'',%L)', A, PUB||XG||'image.jpg'));
  perform pg_temp.inv('XREF-13 nor create an exercise that points at another exercise''s folder', pg_temp.refused(r), r);
  r := pg_temp.probe(A, format('select public.update_exercise_media(%L::uuid, %L, null)', idA, PUB||XG||'image.jpg'));
  perform pg_temp.inv('XREF-14 nor do it through update_exercise_media', pg_temp.refused(r) or r = 'ok:0', r);
  r := pg_temp.probe(A, format('update public.custom_exercises set visibility=''global'', submission_status=''pending'' where id=%L', idL));
  perform pg_temp.inv('XREF-15 a LEGACY row with a foreign reference cannot be submitted for publishing until fixed', pg_temp.refused(r), r);
  r := pg_temp.probe(M, format(setimg, PUB||XG||'image.jpg', idP));
  perform pg_temp.inv('XREF-16 content editors are bound too: an admin cannot point a platform exercise at a coach''s folder', pg_temp.refused(r), r);
  -- controls
  r := pg_temp.probe(A, format(setimg, PUB||XG||'image-v3.jpg', idG));
  perform pg_temp.inv('CTL-9 the author points its exercise at a canonical new name in its own folder', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, format(setimg, 'https://proj.supabase.co/storage/v1/render/image/public/exercise-media/'||XA||'image.jpg?width=400&quality=80', idA));
  perform pg_temp.inv('CTL-10 an image-transformation URL for its own object is accepted', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, format('update public.custom_exercises set video_variants=%L::jsonb where id=%L',
         '[{"url":"https://vimeo.com/123","label":"Advanced","type":"vimeo"}]', idA));
  perform pg_temp.inv('CTL-11 an outside (YouTube/Vimeo) video URL is not judged by 205', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, format('update public.custom_exercises set description=''edited'' where id=%L', idL));
  perform pg_temp.inv('CTL-12 an unrelated edit of a legacy row is not blocked', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, format(setimg, PUB||XA||'image.jpg?t=1', idA));
  perform pg_temp.inv('CTL-13 a cache-busting query string on its own object is accepted', pg_temp.ok1(r), r);

  -- ══ D7: exercise_media rows of a published exercise ═══════════════════════════════════════
  r := pg_temp.probe(A, format('insert into public.exercise_media(exercise_id,media_type,url) values (%L,''video'',''https://evil.example/m.mp4'')', idG));
  perform pg_temp.inv('D7-1 the author cannot add a media row its approved exercise does not carry', pg_temp.refused(r), r);
  r := pg_temp.probe(A, format('select public.sync_exercise_relations(%L::uuid, %L::jsonb)', idG,
         '{"video_assets":[{"url":"https://evil.example/m.mp4","type":"demo"}]}'));
  perform pg_temp.inv('D7-2 nor through sync_exercise_relations (the app''s path)', pg_temp.refused(r), r);
  r := pg_temp.probe(A, format('insert into public.exercise_media(exercise_id,media_type,url) values (%L,''video'',%L)', idA, PUB||XG||'image.jpg'));
  perform pg_temp.inv('D7-3 a media row cannot point at another exercise''s folder (even on a private exercise)', pg_temp.refused(r), r);
  r := pg_temp.probe(A, format('insert into public.exercise_media(exercise_id,media_type,url) values (%L,''video'',%L)', idG, 'https://www.youtube.com/watch?v=abc'));
  perform pg_temp.inv('CTL-14 the author adds a media row carrying a URL its approved exercise already carries', pg_temp.ok1(r), r);
  r := pg_temp.probe(A, format('select public.sync_exercise_relations(%L::uuid, %L::jsonb)', idG,
         '{"primary_muscles":["quads"],"video_assets":[{"url":"https://www.youtube.com/watch?v=abc","type":"demo"}]}'));
  perform pg_temp.inv('CTL-15 sync_exercise_relations with the row''s own media still works on a published exercise', r like 'ok:%', r);
  r := pg_temp.probe(A, format('insert into public.exercise_media(exercise_id,media_type,url) values (%L,''video'',''https://evil.example/m.mp4'')', idA));
  perform pg_temp.inv('CTL-16 any outside URL is still accepted on a PRIVATE exercise', pg_temp.ok1(r), r);
  r := pg_temp.probe(M, format('insert into public.exercise_media(exercise_id,media_type,url) values (%L,''video'',''https://cdn.example/m.mp4'')', idG));
  perform pg_temp.inv('CTL-17 an admin adds a media row to a published exercise', pg_temp.ok1(r), r);

  -- ══ EDIT: the legitimate change of a published image (upload new -> repoint -> old cleanup) ══
  r := pg_temp.act(A, pg_temp.s_up(EM, XE||'image-1733200000000.jpg', A));
  perform pg_temp.inv('EDIT-1 the author uploads the replacement under a new name', pg_temp.ok1(r), r);
  r := pg_temp.act(A, format(setimg, PUB||XE||'image-1733200000000.jpg', idE));
  perform pg_temp.inv('EDIT-2 the author repoints its published exercise to the new object (a row write)', pg_temp.ok1(r), r);
  select submission_status into s from public.custom_exercises where id = idE::uuid;
  perform pg_temp.obs('OBS-EDIT status after the repoint (G1 sends it back to review)', coalesce(s,'null'),
          'served_to_client='||pg_temp.sees(D, format('public.custom_exercises where id=%L', idE)));
  r := pg_temp.probe(A, pg_temp.s_ups(EM, XE||'image-1733200000000.jpg', A));
  perform pg_temp.inv('EDIT-3 the replacement is now bound: the author cannot overwrite it', pg_temp.refused(r), r);
  r := pg_temp.act(A, pg_temp.s_del(EM, XE||'image.jpg'));
  perform pg_temp.inv('EDIT-4 the old, no longer referenced object can be cleaned up by the author', pg_temp.ok1(r), r);
end $$;

-- H: shim fidelity for what this harness relies on (Supabase Storage, see shim.sql)
insert into res values ('H1 shim fidelity: (bucket_id, name) is unique for the current version, so upsert conflicts as on Supabase', 'INV',
  exists (select 1 from pg_indexes where schemaname='storage' and tablename='objects' and indexname='idx_objects_current_version'), 'idx_objects_current_version');
do $h$ declare id0 uuid; id1 uuid; v0 text; v1 text; u0 timestamptz; u1 timestamptz; begin
  insert into storage.objects(bucket_id,name,owner_id,version,updated_at) values ('coach-media','h/fidelity.jpg','x','v0', now() - interval '1 day')
    returning id, version, updated_at into id0, v0, u0;
  insert into storage.objects(bucket_id,name,owner_id,version) values ('coach-media','h/fidelity.jpg','x','v1')
    on conflict (bucket_id, name collate "C") where archived_at is null do update set version=excluded.version
    returning id, version, updated_at into id1, v1, u1;
  insert into res values ('H2 shim fidelity: an upsert keeps the row id, takes the new version and stamps updated_at', 'INV',
    id0 = id1 and v1 = 'v1' and u1 > u0, format('id_same=%s version=%s', id0 = id1, v1));
end $h$;
insert into res values ('H3 shim fidelity: storage.foldername returns the folders without the file name', 'INV',
  storage.foldername('exercises/x/file.jpg') = array['exercises','x'], array_to_string(storage.foldername('exercises/x/file.jpg'), '/'));

select case when kind = 'OBS' then 'OBS|' || id || '|' || detail
            when ok then 'PASS|' || id || '|' || coalesce(detail,'')
            else 'FAIL|' || id || '|' || coalesce(detail,'') end
  from res order by kind desc, id;
rollback;
