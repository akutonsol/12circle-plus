-- Migrations 233-234 regression: community member safety (report, block, delete own content) and
-- the admin moderation queue with its append-only trail. OD-33 / D-APP-3.
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
-- Every member write and read is issued as `authenticated` with JWT claims (RLS on); the Admin
-- layer is the EXISTING one (admin_role_assignments -> admin_can): ED holds content_editor
-- (Community view + update), VW holds viewer (Community view only). Every refusal is checked by
-- the table's state, not only by the error, and refusals have positive controls.
-- On 000-219 the rows for 233/234 behaviour FAIL (the reproduction: no delete, no block, an
-- author can un-hide a moderated post, a member can file a pre-resolved report, a report can never
-- be re-filed, no queue, no trail). On 000-234 every row PASSes.
-- Every statement that names a 233/234 object runs inside a helper, so 000-219 replays to rows.
-- Output: `PASS|id|detail` / `FAIL|id|detail` per assertion; `INFO|...` is measured, not judged.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
create temp table ids(k text primary key, v uuid not null);
insert into ids values
  ('A',  'e2200000-0000-0000-0000-0000000000a1'),   -- author
  ('B',  'e2200000-0000-0000-0000-0000000000b1'),   -- reporter / blocker, K's client
  ('C',  'e2200000-0000-0000-0000-0000000000c1'),   -- third member
  ('K',  'e2200000-0000-0000-0000-0000000000d1'),   -- coach of B
  ('ED', 'e2200000-0000-0000-0000-0000000000e1'),   -- admin: content_editor
  ('VW', 'e2200000-0000-0000-0000-0000000000f1'),   -- admin: viewer
  ('PA1','e2200000-0000-0000-0000-00000000aa01'),   -- A's posts
  ('PA2','e2200000-0000-0000-0000-00000000aa02'),
  ('PA3','e2200000-0000-0000-0000-00000000aa03'),
  ('PB1','e2200000-0000-0000-0000-00000000bb01'),   -- B's post
  ('PK1','e2200000-0000-0000-0000-00000000dd01'),   -- K's post
  ('CAB','e2200000-0000-0000-0000-00000000ca01'),   -- A's comment on PB1
  ('CA2','e2200000-0000-0000-0000-00000000ca02'),   -- A's comment on PA1
  ('CC', 'e2200000-0000-0000-0000-00000000cc01'),   -- C's comment on PA1
  ('CB', 'e2200000-0000-0000-0000-00000000cb01'),   -- B's comment on PA1
  ('CC2','e2200000-0000-0000-0000-00000000cc02');   -- C's comment on PA2

-- {KEY} -> 'uuid'::uuid
create function pg_temp.q(t text) returns text language plpgsql as $$
declare r record;
begin
  for r in select k, v from ids order by length(k) desc loop
    t := replace(t, '{'||r.k||'}', quote_literal(r.v)||'::uuid');
  end loop;
  return t;
end $$;

-- As member `who` (role authenticated, RLS on): DML -> 'ok/n=<rows>', error -> '<SQLSTATE>:<msg>'.
create function pg_temp.as_run(who text, stmt text) returns text language plpgsql as $$
declare r text; n int; u uuid := (select v from ids where k = who); s text := pg_temp.q(stmt);
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute s; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 80); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

-- As member `who`: the first column of the first row, as text ('<null>' if none), or 'ERR:<state>:<msg>'.
create function pg_temp.as_val(who text, query text) returns text language plpgsql as $$
declare r text; u uuid := (select v from ids where k = who); s text := pg_temp.q(query);
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute s into r; r := coalesce(r, '<null>');
  exception when others then r := 'ERR:' || sqlstate || ':' || left(sqlerrm, 80); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

-- Signed out (role anon, no claims).
create function pg_temp.anon_run(stmt text) returns text language plpgsql as $$
declare r text; n int; s text := pg_temp.q(stmt);
begin
  perform set_config('request.jwt.claims', '', true);
  set local role anon;
  begin execute s; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 80); end;
  reset role;
  return r;
end $$;

-- The service path: postgres (or `rol`), no JWT.
create function pg_temp.svc_run(stmt text, rol text default null) returns text language plpgsql as $$
declare r text; n int; s text := pg_temp.q(stmt);
begin
  perform set_config('request.jwt.claims', '', true);
  if rol is not null then execute format('set local role %I', rol); end if;
  begin execute s; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 80); end;
  if rol is not null then reset role; end if;
  return r;
end $$;

create function pg_temp.svc_val(query text) returns text language plpgsql as $$
declare r text; s text := pg_temp.q(query);
begin
  begin execute s into r; r := coalesce(r, '<null>');
  exception when others then r := 'ERR:' || sqlstate || ':' || left(sqlerrm, 80); end;
  return r;
end $$;

create function pg_temp.js(t text) returns jsonb language plpgsql as $$
begin return t::jsonb; exception when others then return '{}'::jsonb; end $$;
create function pg_temp.int(t text) returns int language plpgsql as $$
begin return t::int; exception when others then return -1; end $$;

create function pg_temp.ok(id text, cond boolean, detail text) returns void language sql as $$
  insert into res values (id, coalesce(cond, false), detail);
$$;

-- Fixtures (the service path) ----------------------------------------------------------------
insert into auth.users(id,email) select v, lower(k)||'-p5mod@local' from ids where k in ('A','B','C','K','ED','VW')
on conflict (id) do nothing;
update public.user_profiles set first_name = 'Ava', last_name = 'Author' where id = (select v from ids where k='A');
update public.user_profiles set role = 'coach' where id = (select v from ids where k='K');
update public.user_profiles set role = 'client' where id in (select v from ids where k in ('A','B','C'));
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status)
             values ('e2200000-0000-0000-0000-0000000000d1','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ((select v from ids where k='K'), (select v from ids where k='B'), 'active', 'coach');
insert into public.admin_role_assignments(user_id, admin_role) values
  ((select v from ids where k='ED'), 'content_editor'),
  ((select v from ids where k='VW'), 'viewer');
insert into public.community_posts(id,user_id,content) values
  ((select v from ids where k='PA1'), (select v from ids where k='A'), 'A post one'),
  ((select v from ids where k='PA2'), (select v from ids where k='A'), 'A post two'),
  ((select v from ids where k='PA3'), (select v from ids where k='A'), 'A post three'),
  ((select v from ids where k='PB1'), (select v from ids where k='B'), 'B post'),
  ((select v from ids where k='PK1'), (select v from ids where k='K'), 'Coach K post');
insert into public.post_comments(id,post_id,user_id,content) values
  ((select v from ids where k='CAB'), (select v from ids where k='PB1'), (select v from ids where k='A'), 'A on B'),
  ((select v from ids where k='CA2'), (select v from ids where k='PA1'), (select v from ids where k='A'), 'A on own'),
  ((select v from ids where k='CC'),  (select v from ids where k='PA1'), (select v from ids where k='C'), 'C on A'),
  ((select v from ids where k='CB'),  (select v from ids where k='PA1'), (select v from ids where k='B'), 'B on A'),
  ((select v from ids where k='CC2'), (select v from ids where k='PA2'), (select v from ids where k='C'), 'C on A two');
-- PA3 is hidden by a moderator (the service path stands in for admin_moderate_content).
select pg_temp.ok('G00', pg_temp.svc_run($$update public.community_posts
          set moderation_state='hidden', moderation_reason='fixture' where id={PA3}$$) = 'ok/n=1',
       'arranged: the service path still sets moderation_state (positive control for G01-G04)');

-- ═══ G · moderation and deletion columns are server-owned (233 §4) ═══════════════════════════
do $$ declare r text; s text; begin
  r := pg_temp.as_run('A', $q$update public.community_posts set moderation_state='visible' where id={PA3}$q$);
  s := pg_temp.svc_val($q$select moderation_state from public.community_posts where id={PA3}$q$);
  perform pg_temp.ok('G01', s = 'hidden' and r like '42501%',
    'an author cannot un-hide their own moderated post|'||r||' state='||s);

  r := pg_temp.as_run('A', $q$update public.community_posts set moderated_by={ED}, moderation_reason='self-cleared' where id={PA1}$q$);
  s := pg_temp.svc_val($q$select coalesce(moderated_by::text,'none')||'/'||coalesce(moderation_reason,'none') from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('G02', s = 'none/none' and r like '42501%',
    'an author cannot forge moderated_by / moderation_reason on their own post|'||r||' row='||s);

  r := pg_temp.as_run('A', $q$insert into public.community_posts(user_id,content,moderation_state) values ({A},'pre-moderated','removed')$q$);
  s := pg_temp.svc_val($q$select count(*) from public.community_posts where content='pre-moderated'$q$);
  perform pg_temp.ok('G03', s = '0' and r like '42501%',
    'a member cannot insert a post in a moderated state|'||r||' rows='||s);

  r := pg_temp.as_run('A', $q$update public.community_posts set deleted_at = now() where id={PA1}$q$);
  s := pg_temp.svc_val($q$select (deleted_at is null)::text from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('G04', s = 'true' and r like '42501%',
    'deleted_at is set only through delete_own_community_content|'||r||' still-null='||s);

  r := pg_temp.as_run('A', $q$update public.post_comments set post_id={PB1} where id={CA2}$q$);
  s := pg_temp.svc_val($q$select (post_id = {PA1})::text from public.post_comments where id={CA2}$q$);
  perform pg_temp.ok('G05', s = 'true' and r like '42501%',
    'an author cannot move their comment onto another post|'||r||' unmoved='||s);

  r := pg_temp.as_run('A', $q$update public.community_posts set content='A post one (edited)' where id={PA1}$q$);
  perform pg_temp.ok('G06', r = 'ok/n=1', 'control: an author still edits their own post text|'||r);

  r := pg_temp.as_run('C', $q$insert into public.community_posts(user_id,content) values ({C},'C post')$q$);
  perform pg_temp.ok('G07', r = 'ok/n=1', 'control: a member still posts (visible by default)|'||r);
end $$;

-- ═══ D · delete own content: soft by default (233 §1/§5/§6) ════════════════════════════════
do $$ declare r text; s text; a text; b text; c text; begin
  r := pg_temp.as_val('A', $q$select public.delete_own_community_content('post', {PA2})$q$);
  s := pg_temp.svc_val($q$select (deleted_at is not null)::text from public.community_posts where id={PA2}$q$);
  perform pg_temp.ok('D01', r = 'deleted' and s = 'true',
    'the author deletes their post: SOFT by default, the row is kept|rpc='||r||' kept+deleted_at='||s);

  a := pg_temp.as_val('A', $q$select count(*) from public.community_posts where id={PA2}$q$);
  b := pg_temp.as_val('B', $q$select count(*) from public.community_posts where id={PA2}$q$);
  c := pg_temp.as_val('C', $q$select count(*) from public.community_posts where id={PA2}$q$);
  perform pg_temp.ok('D02', a = '0' and b = '0' and c = '0',
    'a deleted post is gone for every member, the author included|A='||a||' B='||b||' C='||c);

  r := pg_temp.as_val('VW', $q$select count(*) from public.community_posts where id={PA2}$q$);
  perform pg_temp.ok('D03', r = '1', 'the Admin layer (Community/view) still reads it (retention = owner)|'||r);

  r := pg_temp.as_val('C', $q$select count(*) from public.post_comments where id={CC2}$q$);
  perform pg_temp.ok('D04', r = '0', 'the thread of a deleted post goes with it (even the commenter''s own)|'||r);

  r := pg_temp.as_val('B', $q$select public.delete_own_community_content('post', {PA1})$q$);
  s := pg_temp.svc_val($q$select (deleted_at is null)::text from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('D05', r like 'ERR:42501%' and s = 'true',
    'a member cannot delete someone else''s post|'||r||' untouched='||s);

  r := pg_temp.as_run('A', $q$delete from public.community_posts where id={PA1}$q$);
  s := pg_temp.svc_val($q$select count(*) from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('D06', s = '1',
    'in soft mode a direct DELETE cannot hard-delete around the RPC|'||r||' rows='||s);

  r := pg_temp.as_val('A', $q$select public.delete_own_community_content('comment', {CA2})$q$);
  s := pg_temp.as_val('C', $q$select count(*) from public.post_comments where post_id={PA1}$q$);
  perform pg_temp.ok('D07', r = 'deleted' and s = '2',
    'the author deletes their comment; the thread count others see drops by one|rpc='||r||' C sees '||s||' of PA1''s comments');

  r := pg_temp.as_val('A', $q$select public.delete_own_community_content('comment', {CA2})$q$);
  perform pg_temp.ok('D08', r = 'already_deleted', 'deleting twice is idempotent|'||r);

  r := pg_temp.anon_run($q$select public.delete_own_community_content('post', {PA1})$q$);
  s := pg_temp.svc_val($q$select (deleted_at is null)::text from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('D09', r not like 'ok%' and s = 'true', 'signed out, nothing is deleted|'||r);

  r := pg_temp.as_val('C', $q$select public.delete_own_community_content('comment', {CB})$q$);
  s := pg_temp.svc_val($q$select (deleted_at is null)::text from public.post_comments where id={CB}$q$);
  perform pg_temp.ok('D10', r like 'ERR:42501%' and s = 'true',
    'a member cannot delete someone else''s comment|'||r||' untouched='||s);
end $$;

-- ═══ B · block (233 §3/§5) ══════════════════════════════════════════════════════════════════
-- A comments on B's post, so A may send B a 'community' notification (209, F2a).
select pg_temp.ok('B00', pg_temp.as_run('A', $q$insert into public.notifications(recipient_id,type,title,body)
                   values ({B},'community','New Comment','Someone commented on your post.')$q$) = 'ok/n=1',
       'arranged: A''s community notification to B is accepted (209)');
select pg_temp.ok('B00k', pg_temp.as_run('K', $q$insert into public.notifications(recipient_id,type,title,body)
                   values ({B},'program_assigned','x','x')$q$) = 'ok/n=1',
       'arranged: coach K''s program_assigned notification to client B is accepted (209)');

do $$ declare r text; s text; a text; b text; begin
  r := pg_temp.as_run('B', $q$insert into public.community_blocks(blocker_id,blocked_id) values ({B},{A})$q$);
  perform pg_temp.ok('B01', r = 'ok/n=1', 'a member blocks another member|'||r);

  a := pg_temp.as_val('B', $q$select count(*) from public.community_posts where user_id={A}$q$);
  b := pg_temp.as_val('B', $q$select count(*) from public.post_comments where user_id={A}$q$);
  perform pg_temp.ok('B02', a = '0' and b = '0',
    'the blocker no longer sees the blocked author''s posts, nor their comments (even on the blocker''s own post)|posts='||a||' comments='||b);

  r := pg_temp.as_val('C', $q$select count(*) from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('B03', r = '1', 'control: a block is the blocker''s alone; others still see the author|'||r);

  r := pg_temp.as_val('A', $q$select count(*) from public.community_blocks$q$);
  perform pg_temp.ok('B04', r = '0', 'the blocked member cannot read that they were blocked|'||r);

  r := pg_temp.as_run('B', $q$insert into public.community_blocks(blocker_id,blocked_id) values ({C},{A})$q$);
  s := pg_temp.svc_val($q$select count(*) from public.community_blocks where blocker_id={C}$q$);
  perform pg_temp.ok('B05', r not like 'ok%' and s = '0', 'a member cannot block on someone else''s behalf|'||r);

  r := pg_temp.as_run('B', $q$insert into public.community_blocks(blocker_id,blocked_id) values ({B},{B})$q$);
  perform pg_temp.ok('B06', r like '23514%', 'a member cannot block themselves|'||r);

  r := pg_temp.as_run('C', $q$insert into public.community_blocks(blocker_id,blocked_id) values ({C},{K})$q$);
  s := pg_temp.as_run('B', $q$delete from public.community_blocks where blocker_id={C}$q$);
  a := pg_temp.svc_val($q$select count(*) from public.community_blocks where blocker_id={C}$q$);
  perform pg_temp.ok('B07', r = 'ok/n=1' and a = '1', 'a member cannot remove someone else''s block|C:'||r||' B-delete:'||s||' left='||a);

  a := pg_temp.as_val('B', $q$select count(*) from public.notifications where type='community' and actor_id={A}$q$);
  b := pg_temp.svc_val($q$select count(*) from public.notifications where type='community' and actor_id={A} and recipient_id={B}$q$);
  perform pg_temp.ok('B08', a = '0' and b = '1',
    'a community notification from a blocked member is not shown (kept, not deleted)|B sees '||a||' stored '||b);

  r := pg_temp.as_run('B', $q$insert into public.community_blocks(blocker_id,blocked_id) values ({B},{K})$q$);
  a := pg_temp.as_val('B', $q$select count(*) from public.notifications where type='program_assigned' and actor_id={K}$q$);
  b := pg_temp.as_val('B', $q$select count(*) from public.community_posts where id={PK1}$q$);
  s := pg_temp.svc_val($q$select status from public.coach_client_relationships where coach_id={K} and client_id={B}$q$);
  perform pg_temp.ok('B09', r = 'ok/n=1' and a = '1' and b = '0' and s = 'active',
    'blocking one''s COACH hides their community posts only: coaching notifications and the relationship are untouched|coach-notif='||a||' coach-post='||b||' rel='||s);

  r := pg_temp.as_run('B', $q$insert into public.post_comments(post_id,user_id,content) values ({PA1},{B},'reply to blocked')$q$);
  s := pg_temp.as_run('B', $q$insert into public.post_reactions(post_id,user_id,reaction_type) values ({PA1},{B},'like')$q$);
  a := pg_temp.svc_val($q$select count(*) from public.post_comments where content='reply to blocked'$q$)
       || '/' || pg_temp.svc_val($q$select count(*) from public.post_reactions where post_id={PA1} and user_id={B}$q$);
  perform pg_temp.ok('B10', a = '0/0' and r like '42501%' and s like '42501%',
    'a member cannot comment on or react to a post they cannot read|comment:'||r||' react:'||s||' rows='||a);

  r := pg_temp.as_run('C', $q$insert into public.post_reactions(post_id,user_id,reaction_type) values ({PA1},{C},'fire')$q$);
  perform pg_temp.ok('B10c', r = 'ok/n=1', 'control: a member reacts to a post they can read|'||r);

  r := pg_temp.as_run('B', $q$delete from public.community_blocks where blocked_id={A}$q$);
  a := pg_temp.as_val('B', $q$select count(*) from public.community_posts where id={PA1}$q$);
  b := pg_temp.as_val('B', $q$select count(*) from public.notifications where type='community' and actor_id={A}$q$);
  perform pg_temp.ok('B11', r = 'ok/n=1' and a = '1' and b = '1',
    'unblocking restores the author''s posts and the kept notification|'||r||' post='||a||' notif='||b);
end $$;

-- ═══ R · reports (233 §7/§8/§9) ═════════════════════════════════════════════════════════════
do $$ declare r text; s text; a text; b text; j jsonb; rid text; begin
  a := pg_temp.as_val('B', $q$select count(*) from public.content_report_reasons$q$);
  b := pg_temp.svc_val($q$select count(*) from public.content_report_reasons where not active$q$);
  perform pg_temp.ok('R00', a = '0' and b = '8',
    'CAP-1-REASON: the seeded reason list is a DRAFT and INACTIVE, so members are offered none|member sees '||a||', inactive drafts '||b);

  r := pg_temp.as_val('B', $q$select public.report_community_content('post', {PA1}, null, ' abusive words ')::text$q$);
  j := pg_temp.js(r);
  rid := j->>'report_id';
  s := pg_temp.svc_val(format($q$select reporter_id::text||'|'||(resolved_at is null)::text||'|'||target_author_id::text||'|'||target_snapshot||'|'||reason
                                  from public.content_reports where id = %L::uuid$q$, rid));
  perform pg_temp.ok('R01', j->>'status' = 'created'
      and s = (select v::text from ids where k='B')||'|true|'||(select v::text from ids where k='A')||'|A post one (edited)|abusive words',
    'a member reports a post: filed open, as themselves, with the author and the text as reported|'||r||' row='||s);

  r := pg_temp.as_val('B', $q$select public.report_community_content('post', {PA1}, null, 'again')::text$q$);
  s := pg_temp.svc_val($q$select count(*) from public.content_reports where reporter_id={B} and target_id={PA1}$q$);
  perform pg_temp.ok('R02', pg_temp.js(r)->>'status' = 'duplicate' and pg_temp.js(r)->>'report_id' = rid and s = '1',
    'reporting the same target again while open is idempotent: duplicate, same report, one row|'||r||' rows='||s);

  r := pg_temp.as_run('B', $q$insert into public.content_reports(reporter_id,target_type,target_id,reason) values ({B},'post',{PA1},'direct dup')$q$);
  s := pg_temp.svc_val($q$select count(*) from public.content_reports where reporter_id={B} and target_id={PA1}$q$);
  perform pg_temp.ok('R02b', r like '23505%' and s = '1', 'a direct duplicate insert is refused by the open-report index|'||r);

  r := pg_temp.as_run('B', $q$insert into public.content_reports(reporter_id,target_type,target_id,reason) values ({A},'post',{PB1},'forged')$q$);
  s := pg_temp.svc_val($q$select count(*) from public.content_reports where reason='forged'$q$);
  perform pg_temp.ok('R03', r not like 'ok%' and s = '0', 'a member cannot file a report as someone else|'||r);

  r := pg_temp.as_run('C', $q$insert into public.content_reports(reporter_id,target_type,target_id,reason) values ({C},'post',{PA1},'D15 shape')$q$);
  a := pg_temp.as_val('B', $q$select count(*) from public.content_reports$q$);
  b := pg_temp.as_val('C', $q$select count(*) from public.content_reports$q$);
  perform pg_temp.ok('R04', r = 'ok/n=1' and a = '1' and b = '1',
    'the direct-insert shape (D15/D16 labs) still files; each member reads only their own report|C insert:'||r||' B sees '||a||' C sees '||b);

  r := pg_temp.as_run('B', $q$update public.content_reports set reason='changed' where reporter_id={B}$q$);
  s := pg_temp.as_run('B', $q$delete from public.content_reports where reporter_id={B}$q$);
  a := pg_temp.svc_val($q$select reason from public.content_reports where id=(select id from public.content_reports where reporter_id={B} and target_id={PA1})$q$);
  perform pg_temp.ok('R05', r not like 'ok%' and s not like 'ok%' and a = 'abusive words',
    'a report cannot be altered or withdrawn after submission|update:'||r||' delete:'||s);

  r := pg_temp.as_run('B', $q$insert into public.content_reports(reporter_id,target_type,target_id,resolved_at,resolved_by) values ({B},'comment',{CC},now(),{ED})$q$);
  s := pg_temp.svc_val($q$select count(*) from public.content_reports where reporter_id={B} and target_id={CC}$q$);
  perform pg_temp.ok('R06', r not like 'ok%' and s = '0',
    'a member cannot file a pre-resolved report or name a resolver|'||r||' rows='||s);

  a := pg_temp.as_val('B', $q$select resolved_by::text from public.content_reports where reporter_id={B} limit 1$q$);
  b := pg_temp.as_val('B', $q$select target_snapshot from public.content_reports where reporter_id={B} limit 1$q$);
  perform pg_temp.ok('R07', a like 'ERR:42501%' and b like 'ERR:42501%',
    'the reporter cannot read who resolved it nor the moderator''s snapshot (NEW-MOD-REPORTER-FEEDBACK)|'||a||' / '||b);

  a := pg_temp.as_val('A', $q$select public.report_community_content('post', {PA1})::text$q$);
  b := pg_temp.as_val('A', $q$select public.report_community_content('user', {A})::text$q$);
  perform pg_temp.ok('R08', a like 'ERR:22023%' and b like 'ERR:22023%',
    'a member cannot report their own content or themselves|'||a||' / '||b);

  a := pg_temp.as_val('B', $q$select public.report_community_content('post', '00000000-0000-0000-0000-0000000000ff')::text$q$);
  b := pg_temp.as_val('B', $q$select public.report_community_content('comment', {PA1})::text$q$);
  perform pg_temp.ok('R09', a like 'ERR:22023%' and b like 'ERR:22023%',
    'a report must name something that exists, of the type it says|'||a||' / '||b);

  r := pg_temp.as_val('B', $q$select public.report_community_content('user', {A}, null, 'member report')::text$q$);
  perform pg_temp.ok('R10', r like '%"created"%', 'a member reports a member|'||r);

  r := pg_temp.as_val('B', format($q$select public.report_community_content('comment', {CC}, null, %L)::text$q$, repeat('x', 1001)));
  s := pg_temp.svc_val($q$select count(*) from public.content_reports where reporter_id={B} and target_id={CC}$q$);
  perform pg_temp.ok('R11', r like 'ERR:22001%' and s = '0', 'the report text is limited to 1000 characters|'||r);

  r := pg_temp.as_val('B', $q$select public.report_community_content('comment', {CC}, 'spam', null)::text$q$);
  perform pg_temp.ok('R12a', r like 'ERR:22023%', 'an INACTIVE (draft) reason code is refused|'||r);
  perform pg_temp.svc_run($q$update public.content_report_reasons set active = true where code = 'spam'$q$);
  a := pg_temp.as_val('B', $q$select string_agg(code, ',') from public.content_report_reasons$q$);
  r := pg_temp.as_val('B', $q$select public.report_community_content('comment', {CC}, 'spam', 'buy now')::text$q$);
  s := pg_temp.svc_val($q$select reason_code from public.content_reports where reporter_id={B} and target_id={CC}$q$);
  perform pg_temp.ok('R12b', a = 'spam' and r like '%"created"%' and s = 'spam',
    'once the owner activates a reason (by data), members see it and can file with it|offered='||a||' '||r);

  r := pg_temp.as_run('C', $q$insert into public.content_reports(reporter_id,target_type,target_id,reason) values ({C},'post',{PA3},'on a hidden post')$q$);
  perform pg_temp.ok('R13', r = 'ok/n=1', 'a post already hidden by a moderator can still be reported (D15 lab order)|'||r);

  r := pg_temp.anon_run($q$select public.report_community_content('post', {PA1})$q$);
  perform pg_temp.ok('R14', r not like 'ok%', 'signed out, nothing can be reported|'||r);

  r := pg_temp.as_val('B', $q$select public.report_community_content('post', {PA2})::text$q$);
  perform pg_temp.ok('R15', r like 'ERR:22023%', 'an author-deleted post cannot be reported (it is gone for members)|'||r);
end $$;

-- ═══ M · the queue, the actions, the trail (234) ════════════════════════════════════════════
do $$ declare r text; s text; a text; b text; n0 int; n1 int; begin
  r := pg_temp.as_val('B', $q$select count(*) from public.admin_moderation_queue()$q$);
  perform pg_temp.ok('M01', r like 'ERR:42501%', 'a member cannot read the moderation queue|'||r);

  a := pg_temp.as_val('B', $q$select count(*) from public.moderation_actions$q$);
  s := pg_temp.as_run('B', $q$insert into public.moderation_actions(action,target_type,target_id) values ('content_hidden','post',{PA1})$q$);
  perform pg_temp.ok('M02', (a = '0' or a like 'ERR:%') and s not like 'ok%',
    'a member can neither read nor write the moderation trail|read='||a||' write='||s);

  a := pg_temp.as_val('VW', $q$select open_reports||'|'||reported_text||'|'||author_name||'|'||moderation_state from public.admin_moderation_queue() where target_id={PA1}$q$);
  b := pg_temp.as_val('VW', $q$select count(*) from public.admin_moderation_queue() q
                              where q.target_id={PA1} and (q::text like '%'||{B}::text||'%' or q::text like '%'||{C}::text||'%')$q$);
  perform pg_temp.ok('M03', a = '2|A post one (edited)|Ava Author|visible' and b = '0',
    'Community/view reads the queue grouped by target, with context and WITHOUT the reporters|'||a||' reporter-ids-in-row='||b);

  r := pg_temp.as_val('VW', $q$select public.admin_act_on_reports('post', {PA1}, 'hide', 'x')$q$);
  s := pg_temp.svc_val($q$select moderation_state||'/'||(select count(*) from public.content_reports where target_id={PA1} and resolved_at is null) from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('M04', r like 'ERR:42501%' and s = 'visible/2', 'a role without Community/update cannot act|'||r||' '||s);
  r := pg_temp.as_val('VW', $q$select public.admin_act_on_reports('post', {PA1}, 'dismiss', 'x')$q$);
  s := pg_temp.svc_val($q$select count(*) from public.content_reports where target_id={PA1} and resolved_at is null$q$);
  perform pg_temp.ok('M04b', r like 'ERR:42501%' and s = '2', 'a role without Community/update cannot dismiss either (234''s own gate, not only 170''s)|'||r||' open='||s);

  r := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('post', {PA1}, 'hide', '  ')$q$);
  s := pg_temp.svc_val($q$select moderation_state||'/'||(select count(*) from public.content_reports where target_id={PA1} and resolved_at is null) from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('M05', r like 'ERR:22023%' and s = 'visible/2', 'hiding needs a reason, and a refusal changes nothing (atomic)|'||r||' '||s);

  n0 := pg_temp.int(pg_temp.svc_val($q$select count(*) from public.audit_events where action='community_content.moderate'$q$));
  r := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('post', {PA1}, 'hide', 'harassment confirmed')$q$);
  s := pg_temp.svc_val($q$select moderation_state||'/'||(select string_agg(resolution, ',' order by resolution) from public.content_reports where target_id={PA1})||'/'||(select count(*) from public.content_reports where target_id={PA1} and resolved_at is null) from public.community_posts where id={PA1}$q$);
  perform pg_temp.ok('M06', r = '2' and s = 'hidden/hidden,hidden/0',
    'Community/update hides the post and closes every open report on it in one call|closed='||r||' '||s);

  a := pg_temp.as_val('C', $q$select count(*) from public.community_posts where id={PA1}$q$)
       ||'/'||pg_temp.as_val('B', $q$select count(*) from public.community_posts where id={PA1}$q$)
       ||'/'||pg_temp.as_val('A', $q$select count(*) from public.community_posts where id={PA1}$q$)
       ||'/'||pg_temp.as_val('C', $q$select count(*) from public.post_comments where post_id={PA1}$q$);
  perform pg_temp.ok('M06b', a = '0/0/1/0',
    'hidden content disappears for members (the reporter included) with its thread; the author keeps their own (CAP-1-1)|C/B/A/C-thread='||a);

  r := pg_temp.as_run('C', $q$insert into public.post_comments(post_id,user_id,content) values ({PA1},{C},'on hidden')$q$);
  perform pg_temp.ok('M06c', r like '42501%', 'nothing new is added under hidden content|'||r);

  a := pg_temp.svc_val($q$select count(*) from public.moderation_actions where target_id={PA1} and action='content_hidden' and actor_id={ED} and reason='harassment confirmed' and subject_id={A}$q$);
  b := pg_temp.svc_val($q$select count(*) from public.moderation_actions where target_id={PA1} and action='report_resolved' and resolution='hidden' and reason='harassment confirmed' and actor_id={ED}$q$);
  perform pg_temp.ok('M07', a = '1' and b = '2', 'the trail records the hide (actor, reason, subject) and each closed report|hide='||a||' closed='||b);

  n1 := pg_temp.int(pg_temp.svc_val($q$select count(*) from public.audit_events where action='community_content.moderate'$q$));
  perform pg_temp.ok('M08', n1 = n0 + 1, '170''s pseudonymised audit_events record is still written|'||n0||'->'||n1);

  r := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('post', {PA1}, 'restore', 'appeal upheld')$q$);
  a := pg_temp.as_val('C', $q$select count(*) from public.community_posts where id={PA1}$q$);
  b := pg_temp.svc_val($q$select count(*) from public.moderation_actions where target_id={PA1} and action='content_restored' and reason='appeal upheld'$q$);
  perform pg_temp.ok('M09', r = '0' and a = '1' and b = '1', 'restore makes it visible again, recorded|closed='||r||' C sees '||a||' trail='||b);

  r := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('comment', {CC}, 'dismiss', 'not spam')$q$);
  a := pg_temp.svc_val($q$select moderation_state from public.post_comments where id={CC}$q$);
  b := pg_temp.svc_val($q$select resolution||'/'||resolution_note from public.content_reports where target_id={CC}$q$);
  s := pg_temp.svc_val($q$select count(*) from public.moderation_actions where target_id={CC} and action='report_resolved' and resolution='dismissed' and reason='not spam'$q$);
  perform pg_temp.ok('M10', r = '1' and a = 'visible' and b = 'dismissed/not spam' and s = '1',
    'dismiss leaves the content as it is, closes the report, records the reason|'||r||' '||a||' '||b||' trail='||s);

  r := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('comment', {CC}, 'dismiss', null)$q$);
  perform pg_temp.ok('M11', r like 'ERR:22023%', 'dismissing a target with no open report is refused|'||r);

  a := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('user', {A}, 'hide', 'x')$q$);
  b := pg_temp.as_val('ED', $q$select public.admin_act_on_reports('user', {A}, 'dismiss', null)$q$);
  perform pg_temp.ok('M12', a like 'ERR:22023:a report about a member%' and b = '1',
    'a member report can only be dismissed here (account action = NEW-MOD-ACCOUNT-ACTION)|hide:'||a||' dismiss:'||b);

  n0 := pg_temp.int(pg_temp.svc_val($q$select count(*) from public.moderation_actions$q$));
  a := pg_temp.svc_run($q$update public.moderation_actions set reason = 'rewritten'$q$);
  b := pg_temp.svc_run($q$delete from public.moderation_actions$q$);
  s := pg_temp.svc_run($q$truncate public.moderation_actions$q$);
  r := pg_temp.svc_run($q$delete from public.moderation_actions$q$, 'service_role');
  n1 := pg_temp.int(pg_temp.svc_val($q$select count(*) from public.moderation_actions where reason is distinct from 'rewritten'$q$));
  perform pg_temp.ok('M13', a like '42501%' and b like '42501%' and s like '42501%' and r not like 'ok%' and n1 = n0 and n0 > 0,
    'the trail is append-only: UPDATE, DELETE, TRUNCATE refused (postgres and service_role)|'||a||' | '||b||' | '||s||' | '||r||' rows '||n0||'->'||n1);

  a := pg_temp.svc_val($q$select count(*) from public.moderation_actions where target_id={PA2} and action='content_deleted_by_author' and actor_id={A}$q$);
  perform pg_temp.ok('M14', a = '1', 'an author''s soft delete is in the trail|'||a);

  r := pg_temp.as_run('C', $q$insert into public.content_reports(reporter_id,target_type,target_id,reason) values ({C},'post',{PB1},'170 path')$q$);
  s := pg_temp.svc_val($q$select id from public.content_reports where reporter_id={C} and target_id={PB1}$q$);
  a := pg_temp.as_val('ED', format('select public.admin_resolve_report(%L::uuid)::text', s));
  b := pg_temp.svc_val(format($q$select count(*) from public.moderation_actions where report_id=%L::uuid and action='report_resolved' and actor_id={ED}$q$, s));
  perform pg_temp.ok('M15', b = '1', '170''s admin_resolve_report, called directly, is recorded too|'||a||' trail='||b);

  r := pg_temp.as_val('B', $q$select public.report_community_content('post', {PA1}, null, 're-offended')::text$q$);
  perform pg_temp.ok('M16', r like '%"created"%', 'after a report is closed, the same member can report the same post again|'||r);

  a := pg_temp.as_val('VW', $q$select (count(*) > 0)::text from public.moderation_actions$q$);
  perform pg_temp.ok('M17', a = 'true', 'Community/view reads the trail|'||a);

  r := pg_temp.anon_run($q$select * from public.admin_moderation_queue()$q$);
  s := pg_temp.anon_run($q$select public.admin_act_on_reports('post', {PA1}, 'dismiss', null)$q$);
  perform pg_temp.ok('M18', r not like 'ok%' and s not like 'ok%', 'signed out, no queue and no action|'||r||' / '||s);
end $$;

-- ═══ N · notifications and counts after moderation ══════════════════════════════════════════
do $$ declare a text; b text; begin
  a := pg_temp.svc_val($q$select body||'|'||coalesce(data::text,'null') from public.notifications where actor_id={A} and type='community'$q$);
  perform pg_temp.ok('N01', a = 'Someone commented on your post.|null',
    'a community notification carries fixed text and no post id or text, so it cannot surface hidden or deleted content|'||a);

  a := pg_temp.as_val('C', $q$select count(*) from public.post_comments c join public.community_posts p on p.id = c.post_id where p.user_id = {A}$q$);
  b := pg_temp.svc_val($q$select count(*) from public.post_comments c join public.community_posts p on p.id = c.post_id
                          where p.user_id = {A} and p.deleted_at is null and p.moderation_state = 'visible' and c.deleted_at is null and c.moderation_state = 'visible'$q$);
  perform pg_temp.ok('N02', a = b, 'the comments a member can read are exactly the visible, undeleted ones on visible, undeleted posts|member='||a||' expected='||b);
end $$;

-- ═══ H · the one-line hard-delete switch (last: it changes the mode) ════════════════════════
do $h$ declare r text; a text; b text; c text; begin
  perform pg_temp.svc_run($q$create or replace function public.community_delete_mode() returns text
                             language sql immutable set search_path = public, pg_temp as $f$ select 'hard'::text $f$$q$);
  r := pg_temp.as_val('A', $q$select public.delete_own_community_content('post', {PA1})$q$);
  a := pg_temp.svc_val($q$select count(*) from public.community_posts where id={PA1}$q$);
  b := pg_temp.svc_val($q$select count(*) from public.post_comments where post_id={PA1}$q$);
  c := pg_temp.svc_val($q$select count(*) from public.moderation_actions where target_id={PA1} and action='content_hard_deleted' and actor_id={A}$q$);
  perform pg_temp.ok('H01', r = 'deleted' and a = '0' and b = '0' and c = '1',
    'switched to hard: the RPC deletes the row (thread cascades), and the trail records it|'||r||' rows='||a||' comments='||b||' trail='||c);
  r := pg_temp.as_run('C', $q$delete from public.community_posts where user_id={C} and content='C post'$q$);
  perform pg_temp.ok('H02', r = 'ok/n=1', 'switched to hard: a member''s direct delete of their own post works again|'||r);
end $h$;

select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
rollback;
