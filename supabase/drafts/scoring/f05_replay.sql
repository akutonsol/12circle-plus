-- p5_f05_replay.sql -- F05 (who may create challenges): one harness for the three PROVISIONAL variants.
-- LOOPBACK, ROLLED BACK. Run with -v variant=none|A|B|C on a replay with that variant applied (none = 000-207
-- as is: the reproduction -- F05-1 FAILs there by design, the member creates a challenge).
-- Each row states the variant's expected outcome; PASS = the database did what the variant promises.
\set ON_ERROR_STOP off
begin;
select set_config('f05.variant', :'variant', true);
create temp table res(id text, ok boolean, detail text); grant all on res to authenticated;
create function pg_temp.run_as(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate||':'||left(sqlerrm,50); end;
  reset role; perform set_config('request.jwt.claims', '', true); return r;
end $$;
-- expected: 'ok' (the write lands) or 'no' (refused: an error or 0 rows) per variant
create function pg_temp.want(w0 text, wa text, wb text, wc text) returns text language sql as $$
  select case current_setting('f05.variant') when 'none' then w0 when 'A' then wa when 'B' then wb when 'C' then wc end $$;
insert into auth.users(id,email) values
 ('f0500000-0000-0000-0000-0000000000a1','f05-member@local'),
 ('f0500000-0000-0000-0000-0000000000c1','f05-coach@local'),
 ('f0500000-0000-0000-0000-0000000000d1','f05-admin@local');
update public.user_profiles set role='coach' where id='f0500000-0000-0000-0000-0000000000c1';
update public.user_profiles set role='admin' where id='f0500000-0000-0000-0000-0000000000d1';
insert into public.challenges(id,title,type,coach_id,status) values
 ('f0500000-0000-0000-0000-00000000cc01','Coach legacy','workout','f0500000-0000-0000-0000-0000000000c1','active'),
 ('f0500000-0000-0000-0000-00000000cc02','Member legacy','workout','f0500000-0000-0000-0000-0000000000a1','active'),
 ('f0500000-0000-0000-0000-00000000cc03','Member legacy 2','workout','f0500000-0000-0000-0000-0000000000a1','active');
do $$
declare M uuid:='f0500000-0000-0000-0000-0000000000a1'; K uuid:='f0500000-0000-0000-0000-0000000000c1'; A uuid:='f0500000-0000-0000-0000-0000000000d1';
  r text; w text; x text;
  ins text := $q$insert into public.challenges(title,type,target_value,unit,coach_id,status) values ('%s','workout',10,'workouts',%L,'active')$q$;
begin
  if current_setting('f05.variant') not in ('none','A','B','C') then raise exception 'variant must be none|A|B|C'; end if;
  -- the app's createChallenge payload ({...data, coach_id: me, status: 'active'}; live_challenge_service.dart)
  r := pg_temp.run_as(M, format(ins, 'by member', M)); w := pg_temp.want('ok','no','no','no');
  insert into res values ('F05-1 a member creates a challenge (expected '||w||')', (r='ok/n=1') = (w='ok'), r);
  r := pg_temp.run_as(K, format(ins, 'by coach', K)); w := pg_temp.want('ok','ok','no','no');
  insert into res values ('F05-2 a coach creates a challenge (expected '||w||')', (r='ok/n=1') = (w='ok'), r);
  r := pg_temp.run_as(A, format(ins, 'by admin', A)); w := pg_temp.want('ok','ok','ok','no');
  insert into res values ('F05-3 an admin creates a challenge (expected '||w||')', (r='ok/n=1') = (w='ok'), r);
  r := pg_temp.run_as(M, format(ins, 'forged coach', K));
  insert into res values ('F05-4 nobody creates a challenge in another account''s name (every variant)', r !~ '^ok/n=1', r);
  r := pg_temp.run_as(M, $q$update public.challenges set target_value=1, title='edited' where id='f0500000-0000-0000-0000-00000000cc02'$q$);
  select title into x from public.challenges where id='f0500000-0000-0000-0000-00000000cc02'; w := pg_temp.want('ok','no','no','no');
  insert into res values ('F05-5 a member edits a challenge it created earlier (expected '||w||')', (x='edited') = (w='ok'), r||' title='||x);
  r := pg_temp.run_as(M, $q$delete from public.challenges where id='f0500000-0000-0000-0000-00000000cc03'$q$);
  insert into res values ('F05-6 a member can still delete a challenge it created earlier (every variant)', r='ok/n=1', r);
  r := pg_temp.run_as(K, $q$update public.challenges set title='coach edit' where id='f0500000-0000-0000-0000-00000000cc01'$q$);
  select title into x from public.challenges where id='f0500000-0000-0000-0000-00000000cc01'; w := pg_temp.want('ok','ok','no','no');
  insert into res values ('F05-7 a coach edits its own challenge (expected '||w||')', (x='coach edit') = (w='ok'), r||' title='||x);
  r := pg_temp.run_as(M, format($q$insert into public.challenge_participants(challenge_id,user_id,current_progress) values ('f0500000-0000-0000-0000-00000000cc01',%L,0)$q$, M));
  x := pg_temp.run_as(M, $q$select 1 from public.challenges where status='active'$q$);
  insert into res values ('F05-8 every member still reads and joins active challenges (every variant)', r='ok/n=1' and x like 'ok/n=%' and x <> 'ok/n=0', r||' / read '||x);
end $$;
select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
