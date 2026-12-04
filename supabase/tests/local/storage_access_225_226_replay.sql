-- Migrations 225 (avatars cannot be listed) and 226 (editorial-review fields are the content
-- editors'), plus the private-media read matrix and the review-state observations of the Phase 5
-- storage run (goals 3 and 4). LOCAL REPLAY only (loopback scratch DB; one transaction, ROLLED BACK).
--
-- Reads are what Storage's list / sign / info routes run AS THE CALLER under RLS (a SELECT on
-- storage.objects). Writes are the permission probe (see storage_publish_210_replay.sql).
-- Output: PASS|id|detail / FAIL|id|detail; OBS|id|outcome|detail = owner-decision observations
-- (OD-10, OD-32 L1, 15b), not counted.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, kind text, ok boolean, detail text);
grant all on res to authenticated, anon, service_role;
grant usage on schema storage to authenticated, anon, service_role;
grant select, insert, update, delete on storage.objects to authenticated, anon, service_role;

create function pg_temp.setu(u uuid) returns void language plpgsql as $$
begin
  if u is null then
    perform set_config('request.jwt.claims', json_build_object('role','anon')::text, true);
    set local role anon;
  else
    perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
    set local role authenticated;
  end if;
end $$;
create function pg_temp.probe(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform pg_temp.setu(u);
  begin
    execute stmt; get diagnostics n = row_count;
    raise exception using errcode = 'P0R01', message = 'probe rollback';
  exception when others then
    r := case when sqlstate = 'P0R01' then 'ok:'||n else sqlstate end;
  end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.act(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform pg_temp.setu(u);
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
create function pg_temp.svc(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('role','service_role')::text, true);
  set local role service_role;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return r;
end $$;
-- how many storage.objects rows u sees in bucket b (the list API), optionally only names like p
create function pg_temp.sees(u uuid, b text, p text default '%') returns int language plpgsql as $$
declare n int;
begin
  perform pg_temp.setu(u);
  begin
    select count(*) into n from storage.objects where bucket_id = b and name like p;
  exception when others then n := -1; end;
  reset role; perform set_config('request.jwt.claims', '', true);
  return n;
end $$;
create function pg_temp.inv(id text, ok boolean, detail text) returns void language sql as
  $$ insert into res values (id, 'INV', ok, detail) $$;
create function pg_temp.obs(id text, outcome text, detail text) returns void language sql as
  $$ insert into res values (id, 'OBS', null, outcome || '|' || detail) $$;
create function pg_temp.yn(r text) returns text language sql as
  $$ select case when r like 'ok:1%' then 'ALLOWED' else 'REFUSED' end || ' (' || r || ')' $$;
create function pg_temp.s_up(b text, n text, o uuid) returns text language sql as $$
  select format('insert into storage.objects(name,bucket_id,owner,owner_id,metadata,version) values (%L,%L,%L,%L,''{}'',gen_random_uuid()::text)', n, b, o, o::text) $$;
create function pg_temp.s_ups(b text, n text, o uuid) returns text language sql as $$
  select format('insert into storage.objects(name,bucket_id,owner,owner_id,metadata,version) values (%L,%L,%L,%L,''{"v":2}'',gen_random_uuid()::text) '
             || 'on conflict (bucket_id, name collate "C") where archived_at is null do update set owner=excluded.owner, owner_id=excluded.owner_id, '
             || 'metadata=excluded.metadata, user_metadata=excluded.user_metadata, version=excluded.version returning bucket_id, name, version', n, b, o, o::text) $$;

insert into storage.buckets(id,name,public) values ('avatars','avatars',true),('coach-media','coach-media',true),
  ('exercise-media','exercise-media',true),('progress-photos','progress-photos',false),('chat-media','chat-media',false)
on conflict (id) do nothing;

-- A coach of C (active) · E C's former coach (cancelled) · F coach pending with C · B unrelated
-- coach · C client · D unrelated client · M admin · K content manager.
insert into auth.users(id,email) values
  ('a2210000-0000-0000-0000-0000000000a1','sp225-a@local'), ('a2210000-0000-0000-0000-0000000000b1','sp225-b@local'),
  ('a2210000-0000-0000-0000-0000000000c1','sp225-c@local'), ('a2210000-0000-0000-0000-0000000000d1','sp225-d@local'),
  ('a2210000-0000-0000-0000-0000000000e1','sp225-e@local'), ('a2210000-0000-0000-0000-0000000000f1','sp225-f@local'),
  ('a2210000-0000-0000-0000-0000000000e9','sp225-m@local'), ('a2210000-0000-0000-0000-0000000000c9','sp225-k@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id in ('a2210000-0000-0000-0000-0000000000a1','a2210000-0000-0000-0000-0000000000b1',
  'a2210000-0000-0000-0000-0000000000e1','a2210000-0000-0000-0000-0000000000f1');
update public.user_profiles set role='admin' where id='a2210000-0000-0000-0000-0000000000e9';
update public.user_profiles set role='content_manager' where id='a2210000-0000-0000-0000-0000000000c9';
set local session_replication_role = replica;   -- fixtures as a live project already holds them
insert into public.coach_client_relationships(id,coach_id,client_id,status,activated_at) values
  ('a2210000-0000-0000-0000-00000000aac1','a2210000-0000-0000-0000-0000000000a1','a2210000-0000-0000-0000-0000000000c1','active',now()),
  ('a2210000-0000-0000-0000-00000000eec1','a2210000-0000-0000-0000-0000000000e1','a2210000-0000-0000-0000-0000000000c1','cancelled',now() - interval '90 days'),
  ('a2210000-0000-0000-0000-00000000ffc1','a2210000-0000-0000-0000-0000000000f1','a2210000-0000-0000-0000-0000000000c1','pending',null);
insert into public.conversations(id,participant_1,participant_2) values
  ('a2210000-0000-0000-0000-0000000c0aac','a2210000-0000-0000-0000-0000000000a1','a2210000-0000-0000-0000-0000000000c1');
set local session_replication_role = origin;
insert into storage.objects(bucket_id,name,owner,owner_id,version) values
  ('avatars','a2210000-0000-0000-0000-0000000000a1/avatar.jpg','a2210000-0000-0000-0000-0000000000a1','a2210000-0000-0000-0000-0000000000a1','v1'),
  ('avatars','a2210000-0000-0000-0000-0000000000c1/avatar.png','a2210000-0000-0000-0000-0000000000c1','a2210000-0000-0000-0000-0000000000c1','v1'),
  ('progress-photos','a2210000-0000-0000-0000-0000000000c1/front.jpg','a2210000-0000-0000-0000-0000000000c1','a2210000-0000-0000-0000-0000000000c1','v1'),
  ('chat-media','messages/a2210000-0000-0000-0000-0000000c0aac/a2210000-0000-0000-0000-0000000000c1/1.jpg','a2210000-0000-0000-0000-0000000000c1','a2210000-0000-0000-0000-0000000000c1','v1'),
  ('coach-media','coach-videos/a2210000-0000-0000-0000-0000000000a1/a2210000-0000-0000-0000-0000000000c1/1.mp4','a2210000-0000-0000-0000-0000000000a1','a2210000-0000-0000-0000-0000000000a1','v1'),
  ('coach-media','voice/a2210000-0000-0000-0000-0000000000a1/ex-1.m4a','a2210000-0000-0000-0000-0000000000a1','a2210000-0000-0000-0000-0000000000a1','v1');

do $$
declare
  A constant uuid := 'a2210000-0000-0000-0000-0000000000a1';
  B constant uuid := 'a2210000-0000-0000-0000-0000000000b1';
  C constant uuid := 'a2210000-0000-0000-0000-0000000000c1';
  D constant uuid := 'a2210000-0000-0000-0000-0000000000d1';
  E constant uuid := 'a2210000-0000-0000-0000-0000000000e1';
  F constant uuid := 'a2210000-0000-0000-0000-0000000000f1';
  M constant uuid := 'a2210000-0000-0000-0000-0000000000e9';
  K constant uuid := 'a2210000-0000-0000-0000-0000000000c9';
  conv constant text := 'a2210000-0000-0000-0000-0000000c0aac';
  ins constant text := 'insert into public.custom_exercises(id,coach_id,name,visibility,submission_status%s) values (%L,%L,%L,''private'',null%s)';
  r text; n int; who record;
begin
  -- ══ AV: avatars (225) ═══════════════════════════════════════════════════════════════════════
  n := pg_temp.sees(null, 'avatars');
  perform pg_temp.inv('AV-1 anon cannot list the avatars bucket (FAILS before 225: enumerates every user id)', n = 0, 'rows=' || n);
  n := pg_temp.sees(D, 'avatars');
  perform pg_temp.inv('AV-2 a signed-in user cannot list other users'' avatar objects (FAILS before 225)', n = 0, 'rows=' || n);
  n := pg_temp.sees(A, 'avatars');
  perform pg_temp.inv('AV-3 a user reads exactly its own avatar object row (control half: its own is visible)', n = 1, 'rows=' || n);
  r := pg_temp.probe(A, pg_temp.s_ups('avatars', A::text || '/avatar.jpg', A));
  perform pg_temp.inv('AV-4 control: the app''s repeat avatar upload (upsert:true, RETURNING) still works', r = 'ok:1', r);
  r := pg_temp.probe(D, pg_temp.s_ups('avatars', D::text || '/avatar.jpg', D));
  perform pg_temp.inv('AV-5 control: a first avatar upload works', r = 'ok:1', r);
  r := pg_temp.probe(D, pg_temp.s_ups('avatars', C::text || '/avatar.png', D));
  perform pg_temp.inv('AV-6 a user cannot overwrite another user''s avatar', r <> 'ok:1', r);

  -- ══ PP: progress photos (029/136/137, private bucket) ═══════════════════════════════════════
  perform pg_temp.inv('PP-1 the client lists its own progress photos', pg_temp.sees(C, 'progress-photos') = 1, 'rows=' || pg_temp.sees(C, 'progress-photos'));
  perform pg_temp.inv('PP-2 the ACTIVE coach lists them', pg_temp.sees(A, 'progress-photos') = 1, 'rows=' || pg_temp.sees(A, 'progress-photos'));
  for who in select * from (values ('PP-3 a FORMER (cancelled) coach', E), ('PP-4 a PENDING coach', F), ('PP-5 an unrelated coach', B),
                                   ('PP-6 an unrelated client', D), ('PP-7 a content manager', K), ('PP-8 anon', null::uuid)) t(lbl, u) loop
    n := pg_temp.sees(who.u, 'progress-photos');
    perform pg_temp.inv(who.lbl || ' sees no progress-photo object (no name, no id)', n = 0, 'rows=' || n);
  end loop;
  r := pg_temp.probe(A, pg_temp.s_up('progress-photos', C::text || '/planted.jpg', A));
  perform pg_temp.inv('PP-9 the coach cannot write into the client''s photo folder', r <> 'ok:1', r);
  r := pg_temp.probe(C, pg_temp.s_up('progress-photos', C::text || '/side.jpg', C));
  perform pg_temp.inv('PP-10 control: the client uploads its own photo', r = 'ok:1', r);

  -- ══ CM: chat media (130, private bucket) ═════════════════════════════════════════════════
  perform pg_temp.inv('CM-1 both participants list the conversation''s media',
    pg_temp.sees(A, 'chat-media') = 1 and pg_temp.sees(C, 'chat-media') = 1,
    format('a=%s c=%s', pg_temp.sees(A, 'chat-media'), pg_temp.sees(C, 'chat-media')));
  for who in select * from (values ('CM-2 a former coach', E), ('CM-3 an unrelated coach', B), ('CM-4 an unrelated client', D),
                                   ('CM-5 an admin (no participant)', M), ('CM-6 anon', null::uuid)) t(lbl, u) loop
    n := pg_temp.sees(who.u, 'chat-media');
    perform pg_temp.inv(who.lbl || ' sees no chat-media object', n = 0, 'rows=' || n);
  end loop;
  r := pg_temp.probe(A, format('delete from storage.objects where bucket_id=''chat-media'' and name like %L', 'messages/'||conv||'/'||C::text||'/%'));
  perform pg_temp.inv('CM-7 a participant cannot delete the OTHER participant''s media (0 rows)', r = 'ok:0', r);
  r := pg_temp.probe(A, pg_temp.s_up('chat-media', 'messages/'||conv||'/'||C::text||'/forged.jpg', A));
  perform pg_temp.inv('CM-8 a participant cannot upload under the other participant''s id', r <> 'ok:1', r);

  -- ══ CV: coach videos to a named client (199) ══════════════════════════════════════════════
  perform pg_temp.inv('CV-1 the coach and that client list the video',
    pg_temp.sees(A, 'coach-media', 'coach-videos/%') = 1 and pg_temp.sees(C, 'coach-media', 'coach-videos/%') = 1, 'ok');
  for who in select * from (values ('CV-2 an unrelated client', D), ('CV-3 another coach', B), ('CV-4 anon', null::uuid)) t(lbl, u) loop
    n := pg_temp.sees(who.u, 'coach-media', 'coach-videos/%');
    perform pg_temp.inv(who.lbl || ' cannot list a coach''s video to a named client', n = 0, 'rows=' || n);
  end loop;

  -- ══ relationship / conversation ends ═════════════════════════════════════════════════════
  set local session_replication_role = replica;
  update public.coach_client_relationships set status = 'cancelled', cancelled_at = now() where id = 'a2210000-0000-0000-0000-00000000aac1';
  set local session_replication_role = origin;
  n := pg_temp.sees(A, 'progress-photos');
  perform pg_temp.inv('END-1 once the relationship is cancelled the coach no longer sees the photos', n = 0, 'rows=' || n);
  n := pg_temp.sees(A, 'chat-media');
  perform pg_temp.obs('END-2 after the relationship ends, the former coach still lists the conversation''s media',
    case when n > 0 then 'VISIBLE' else 'HIDDEN' end, 'chat media follows the conversation, not the relationship (130 by design; rows=' || n || ')');
  begin
    delete from public.conversations where id = conv::uuid;
    n := pg_temp.sees(C, 'chat-media');
    perform pg_temp.inv('END-3 once the conversation row is gone no participant lists its media', n = 0, 'rows=' || n);
    perform pg_temp.obs('END-4 the conversation''s objects remain in the bucket (orphaned)',
      (select count(*)::text from storage.objects where bucket_id = 'chat-media' and name like 'messages/'||conv||'/%'),
      'undeletable by any end user once the conversation is gone; service role only (130 notes the same for legacy paths)');
  exception when others then
    perform pg_temp.inv('END-3 once the conversation row is gone no participant lists its media', false, 'delete failed ' || sqlstate);
  end;

  -- ══ observations (owner decisions, not defects) ══════════════════════════════════════════
  n := pg_temp.sees(D, 'coach-media', 'voice/%');
  perform pg_temp.obs('OB-1 an unrelated client lists a coach''s exercise voice notes (voice/<coach>/...)',
    case when n > 0 then 'VISIBLE' else 'HIDDEN' end, 'P3 open; coach-media read policy (199) narrows coach-videos only; bucket public (15b)');
  insert into storage.objects(bucket_id,name,owner_id,version) values ('exercise-media','exercises/00000000-0000-0000-0000-000000000000/x.jpg','x','v1');
  n := pg_temp.sees(null, 'exercise-media');
  perform pg_temp.obs('OB-2 anon lists exercise-media (private exercises'' media included)',
    case when n > 0 then 'VISIBLE' else 'HIDDEN' end, 'OD-32 L1 (draft PROV_MEDIA_LISTING_L1)');

  -- ══ ED: editorial-review fields (226) ════════════════════════════════════════════════════
  r := pg_temp.probe(A, format(ins, ',content_status', 'a2210000-0000-0000-0000-0000000ed001', A, 'sp225 forged', ',''published'''));
  perform pg_temp.inv('ED-1 an author cannot create its exercise as published editorial content (FAILS before 226)', r = '42501', r);
  r := pg_temp.probe(A, format(ins, ',human_reviewed,last_reviewed_by,last_reviewed_at', 'a2210000-0000-0000-0000-0000000ed002', A, 'sp225 forged',
                               format(',true,%L,now()', M)));
  perform pg_temp.inv('ED-2 an author cannot create its exercise as human-reviewed by an admin (FAILS before 226)', r = '42501', r);
  r := pg_temp.probe(A, format(ins, ',ai_confidence', 'a2210000-0000-0000-0000-0000000ed003', A, 'sp225 forged', ',100'));
  perform pg_temp.inv('ED-3 an author cannot create its exercise with AI confidence 100 (AI-coach certified) (FAILS before 226)', r = '42501', r);
  r := pg_temp.probe(D, format(ins, ',content_status,human_reviewed', 'a2210000-0000-0000-0000-0000000ed004', D, 'sp225 forged', ',''approved'',true'));
  perform pg_temp.inv('ED-4 a client cannot create a reviewed exercise either (FAILS before 226)', r = '42501', r);
  r := pg_temp.probe(A, format(ins, ',content_version', 'a2210000-0000-0000-0000-0000000ed008', A, 'sp225 forged', ',7'));
  perform pg_temp.inv('ED-4b an author cannot create its exercise at a later content version (FAILS before 226)', r = '42501', r);
  r := pg_temp.act(A, format(ins, '', 'a2210000-0000-0000-0000-0000000ed005', A, 'sp225 plain', ''));
  perform pg_temp.inv('ED-5 control: an author creates a plain exercise (defaults)', r = 'ok:1', r);
  r := pg_temp.probe(A, 'update public.custom_exercises set human_reviewed = true where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.inv('ED-6 an author cannot mark its exercise human-reviewed (FAILS before 226)', r = '42501', r);
  r := pg_temp.probe(A, 'update public.custom_exercises set content_status = ''published'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.inv('ED-7 an author cannot set its content_status (FAILS before 226)', r = '42501', r);
  r := pg_temp.probe(A, format('update public.custom_exercises set last_reviewed_by = %L where id = ''a2210000-0000-0000-0000-0000000ed005''', M));
  perform pg_temp.inv('ED-8 an author cannot name a reviewer (FAILS before 226)', r = '42501', r);
  r := pg_temp.act(K, 'select public.review_exercise_content(''a2210000-0000-0000-0000-0000000ed005'', ''under_review'')');
  perform pg_temp.inv('ED-9 control: a content manager moves it through review (review_exercise_content)', r = 'ok:1', r);
  r := pg_temp.act(M, 'update public.custom_exercises set content_status = ''published'', human_reviewed = true where id = ''a2210000-0000-0000-0000-0000000ed005''');
  -- Phase 5 integration: from 228 (exercise content review) approval/publication is ONLY a recorded
  -- human review, for admins too, so the direct write above is refused (42501, by 228's design). The
  -- control's purpose -- 226 does not lock editors/admins out of the editorial fields -- is then shown
  -- on the sanctioned path, record_exercise_review. Without 228 the direct write must succeed as before.
  if to_regproc('public.record_exercise_review') is not null then
    r := 'direct=' || r || ' recorded=' || pg_temp.act(M, 'select public.record_exercise_review(''a2210000-0000-0000-0000-0000000ed005'', ''published'', ''ED-10 control'')');
    perform pg_temp.inv('ED-10 control: an admin publishes the exercise (from 228: through a recorded review)',
      r = 'direct=42501 recorded=ok:1'
      and exists (select 1 from public.custom_exercises where id = 'a2210000-0000-0000-0000-0000000ed005'
                   and content_status = 'published' and human_reviewed), r);
  else
    perform pg_temp.inv('ED-10 control: an admin writes the fields directly', r = 'ok:1', r);
  end if;
  r := pg_temp.svc('update public.custom_exercises set ai_confidence = 80 where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.inv('ED-11 control: the service role (enrichment functions) writes ai_confidence', r = 'ok:1', r);
  r := pg_temp.probe(A, 'update public.custom_exercises set name = ''sp225 renamed'', description = ''new text'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.inv('ED-12 control: the author still edits its own (now reviewed) exercise''s own fields', r = 'ok:1', r);
  r := pg_temp.probe(A, format('insert into public.custom_exercises(coach_id,name,slug,visibility) values (%L,''sp225 up'',''sp225-up'',''private'') '
                               || 'on conflict (coach_id, slug) do update set name = excluded.name', A));
  perform pg_temp.inv('ED-13 control: the app''s create upsert on (coach_id, slug) works', r = 'ok:1', r);
  r := pg_temp.probe(A, 'update public.custom_exercises set content_status = content_status, human_reviewed = human_reviewed where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.inv('ED-14 control: writing the SAME values back (a whole-row save) is not refused', r = 'ok:1', r);

  -- ══ RS: review state and publishing (OD-10 -- observations only) ═══════════════════════════
  r := pg_temp.probe(A, 'update public.custom_exercises set visibility = ''global'', submission_status = ''approved'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.obs('RS-1 an author approves its own exercise for every user', pg_temp.yn(r), 'G01/G02 -- OD-10 (G1 would send it to review)');
  r := pg_temp.probe(D, format(ins, '', 'a2210000-0000-0000-0000-0000000ed006', D, 'client ex', '') );
  perform pg_temp.obs('RS-2 a client creates its own exercise row', pg_temp.yn(r), '005 policy has no role check (G01 root) -- OD-10');
  perform pg_temp.act(A, 'update public.custom_exercises set visibility = ''global'', submission_status = ''pending'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  r := pg_temp.probe(K, 'update public.custom_exercises set submission_status = ''approved'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.obs('RS-3 a content manager approves a pending submission', pg_temp.yn(r), 'OD-32 / OD-S4 content-manager review queue');
  r := pg_temp.act(M, format(ins, '', 'a2210000-0000-0000-0000-0000000ed007', M, 'sp225 admin own', ''));
  r := pg_temp.probe(M, 'update public.custom_exercises set visibility = ''global'', submission_status = ''approved'' where id = ''a2210000-0000-0000-0000-0000000ed007''');
  perform pg_temp.obs('RS-4 an admin approves its OWN submission (no second reviewer)', pg_temp.yn(r), 'four-eyes is an owner decision (OD-10/G1)');
  r := pg_temp.act(M, 'update public.custom_exercises set submission_status = ''approved'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  r := pg_temp.probe(M, 'update public.custom_exercises set submission_status = ''rejected'', visibility = ''private'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.obs('RS-5 an admin reverts an approval (approved -> rejected, private)', pg_temp.yn(r), 'works; the app''s rejectGlobalExercise does this');
  r := pg_temp.probe(A, 'update public.custom_exercises set description = ''changed after approval'' where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.obs('RS-6 the author changes an APPROVED exercise''s text, which stays approved', pg_temp.yn(r), 'no re-review without G1 (OD-10); its media cannot change in place (210)');
  r := pg_temp.probe(A, 'delete from public.custom_exercises where id = ''a2210000-0000-0000-0000-0000000ed005''');
  perform pg_temp.obs('RS-7 the author deletes its APPROVED global exercise', pg_temp.yn(r), 'author takedown of shared content -- OD-10 / D8');
end $$;

select case when kind = 'OBS' then 'OBS|' || id || '|' || detail
            when ok then 'PASS|' || id || '|' || coalesce(detail,'')
            else 'FAIL|' || id || '|' || coalesce(detail,'') end
  from res order by kind desc, id;
rollback;
