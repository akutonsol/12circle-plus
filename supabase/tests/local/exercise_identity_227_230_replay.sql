-- Migrations 227-229 regression (OD-34 foundation: stable exercise identity, content review,
-- platform slug). LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   227  ID*  the resolver: exact, then the app's normalisation, ambiguous -> NULL, nothing fuzzy
--        SL*  workout_set_logs.library_exercise_id is set on the app's own write shape
--        PR*  personal records by key: one exercise across spellings, legacy rows counted once,
--             no re-announcement on a re-save or a cascade, PR flag read from the keyed row
--        PX*  prescriptions and the plan generator carry exercise_id; 10 generator names do not
--        BF*  the backfill of legacy rows (needs exercise_identity_227_230_legacy.sql loaded
--             BEFORE 227 -- the .sh --build does that; without it these rows are TOO-FEW)
--   228  RV*  no approval except a recorded human review; the decision audit; readiness
--   229  SG*  platform slugs unique (a missing slug is not refused)
--   230  VW*  one readability rule: the `exercises` view, team exercises' children, and the
--             non-SEC-R3 engine readers (rank_exercises, validate_week, movement_graph)
--
-- Client writes are issued as `authenticated` with JWT claims (RLS on); the service path as
-- `service_role` with no JWT. Every refusal is checked by the table's state and has a positive
-- control. On 000-219 the 227-229 rows FAIL (the reproduction); on 000-229 every row PASSes.
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated, service_role;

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

-- `select (<expr>)::text` as user u (authenticated); the value or the error.
create function pg_temp.val_as(u uuid, expr text) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute 'select (' || expr || ')::text' into r;
  exception when others then r := 'ERR:' || sqlstate || ':' || left(sqlerrm, 60); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return coalesce(r, '<null>');
end $$;

create function pg_temp.run_service(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', '', true);
  set local role service_role;
  begin execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  return r;
end $$;

-- `select (<expr>)::text` on the postgres path; the value or the error.
create function pg_temp.v(expr text) returns text language plpgsql as $$
declare r text;
begin
  begin execute 'select (' || expr || ')::text' into r;
  exception when others then r := 'ERR:' || sqlstate || ':' || left(sqlerrm, 60); end;
  return coalesce(r, '<null>');
end $$;

create function pg_temp.svc(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  begin execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  return r;
end $$;

create function pg_temp.ok(p_id text, p_ok boolean, p_detail text) returns void language sql as $$
  insert into res values (p_id, coalesce(p_ok, false), p_detail);
$$;

-- Fixtures ---------------------------------------------------------------------------------
--   C client (K's)   K coach   E content_manager   A admin   G member (generator)
insert into auth.users(id,email) values
  ('e2200000-0000-0000-0000-0000000000b1','e227-client@local'),
  ('e2200000-0000-0000-0000-0000000000c1','e227-coach@local'),
  ('e2200000-0000-0000-0000-0000000000e1','e227-editor@local'),
  ('e2200000-0000-0000-0000-0000000000a1','e227-admin@local'),
  ('e2200000-0000-0000-0000-0000000000b3','e227-gen@local'),
  ('e2200000-0000-0000-0000-0000000000c2','e227-coach2@local'),
  ('e2200000-0000-0000-0000-0000000000b4','e227-member@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id='e2200000-0000-0000-0000-0000000000c2';
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status) values
               ('e2200000-0000-0000-0000-0000000000c1','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ('e2200000-0000-0000-0000-0000000000c1','e2200000-0000-0000-0000-0000000000b1','active','coach');
update public.user_profiles set role='coach' where id='e2200000-0000-0000-0000-0000000000c1';
update public.user_profiles set role='content_manager' where id='e2200000-0000-0000-0000-0000000000e1';
update public.user_profiles set role='admin' where id='e2200000-0000-0000-0000-0000000000a1';
update public.user_profiles set training_days_per_week=4, training_location='gym', fitness_goal='build_muscle'
 where id='e2200000-0000-0000-0000-0000000000b3';

insert into public.workout_sessions(id,user_id,workout_title,status) values
  ('e2200000-0000-0000-0000-00000000a5b1','e2200000-0000-0000-0000-0000000000b1','Day','in_progress');

-- library fixtures (service path)
insert into public.custom_exercises(id,coach_id,name,slug,visibility,submission_status) values
  ('e2200000-0000-0000-0000-00000000d001',null,'Zq Twin','zq-twin','global','approved'),
  ('e2200000-0000-0000-0000-00000000d002','e2200000-0000-0000-0000-0000000000c1','Zq Twin','zq-twin','global','approved'),
  ('e2200000-0000-0000-0000-00000000d003',null,'Zq-Norm Twin','zq-norm-twin-a','global','approved'),
  ('e2200000-0000-0000-0000-00000000d004',null,'Zq Norm-Twin','zq-norm-twin-b','global','approved'),
  ('e2200000-0000-0000-0000-00000000d005',null,'Zq Exact','zq-exact','global','approved'),
  ('e2200000-0000-0000-0000-00000000d006',null,'Zq-Exact','zq-exact-2','global','approved'),
  ('e2200000-0000-0000-0000-00000000d007','e2200000-0000-0000-0000-0000000000c1','Zq Private Move','zq-private-move','private',null),
  ('e2200000-0000-0000-0000-00000000d008',null,'Zq-NoPR','zq-nopr','global','approved'),
  ('e2200000-0000-0000-0000-00000000d009','e2200000-0000-0000-0000-0000000000c1','Zq Coach Own','zq-coach-own','private',null);
update public.custom_exercises set supports_pr_tracking=false where id='e2200000-0000-0000-0000-00000000d008';
-- visibility fixtures (230): K2's private draft, K's team exercise with children, graph nodes
insert into public.custom_exercises(id,coach_id,name,slug,visibility,submission_status,description,movement_pattern) values
  ('e2200000-0000-0000-0000-00000000d020','e2200000-0000-0000-0000-0000000000c2','Zq K2 Secret Draft','zq-k2-secret','private',null,'secret notes','hip hinge'),
  ('e2200000-0000-0000-0000-00000000d021','e2200000-0000-0000-0000-0000000000c1','Zq K Team Move','zq-k-team','team',null,'team notes',null);
insert into public.exercise_media(exercise_id,media_type,url) values ('e2200000-0000-0000-0000-00000000d021','image','https://example.test/x.png');
insert into public.exercise_tags(exercise_id,tag,tag_type) values ('e2200000-0000-0000-0000-00000000d021','zq','goal');
insert into public.exercise_intelligence(exercise_id) values ('e2200000-0000-0000-0000-00000000d020');
insert into public.movement_nodes(id,node_type,slug,name,ref_id) values
  ('e2200000-0000-0000-0000-00000000e001','exercise','zq-k2-secret','Zq K2 Secret Draft','e2200000-0000-0000-0000-00000000d020'),
  ('e2200000-0000-0000-0000-00000000e002','exercise','zq-exact-node','Zq Exact','e2200000-0000-0000-0000-00000000d005');
insert into public.movement_edges(from_node,to_node,relationship) values
  ('e2200000-0000-0000-0000-00000000e002','e2200000-0000-0000-0000-00000000e001','progression');

do $t$
declare
  C uuid := 'e2200000-0000-0000-0000-0000000000b1';
  K uuid := 'e2200000-0000-0000-0000-0000000000c1';
  E uuid := 'e2200000-0000-0000-0000-0000000000e1';
  A uuid := 'e2200000-0000-0000-0000-0000000000a1';
  G uuid := 'e2200000-0000-0000-0000-0000000000b3';
  L uuid := 'e2200000-0000-0000-0000-0000000000b2';
  K2 uuid := 'e2200000-0000-0000-0000-0000000000c2';
  MEMB uuid := 'e2200000-0000-0000-0000-0000000000b4';
  S uuid := 'e2200000-0000-0000-0000-00000000a5b1';
  PUSH uuid; GOB uuid; BACK uuid; RDL uuid;
  r text; x text; x2 text; n int; m int; j jsonb;
  ins text := 'insert into public.workout_set_logs(session_id,user_id,exercise_name,exercise_id,set_number,reps,weight_kg,completed,set_id) values (%L,%L,%L,%L,%s,5,%s,%L,%L)';
  key_of text := 'coalesce((select to_jsonb(l)->>''library_exercise_id'' from public.workout_set_logs l where set_id=%L), ''<null>'')';
  prs text := 'select count(*) from public.notifications where recipient_id=%L and type=''pr_achieved''';
begin
  select id into PUSH from public.custom_exercises where slug='push-up' and coach_id is null;
  select id into GOB from public.custom_exercises where slug='goblet-squat' and coach_id is null;
  select id into BACK from public.custom_exercises where slug='back-squat' and coach_id is null;
  select id into RDL from public.custom_exercises where slug='romanian-deadlift' and coach_id is null;
  perform set_config('request.jwt.claims', '', true);

  -- ── ID: the resolver ───────────────────────────────────────────────────────────────────
  x := pg_temp.v('public.resolve_library_exercise(''Push-Up'')');
  perform pg_temp.ok('ID01', x = PUSH::text, 'exact "Push-Up" -> the push-up row: '||x);
  x := pg_temp.v('(select match from public.exercise_name_resolution(''push up''))') || '/' ||
       pg_temp.v('public.resolve_library_exercise(''push up'')');
  perform pg_temp.ok('ID02', x = 'normalised/'||PUSH, '"push up" -> normalised push-up: '||x);
  x := pg_temp.v('public.resolve_library_exercise(''Bench Press'')');
  perform pg_temp.ok('ID03', x = '<null>', 'nothing fuzzy: "Bench Press" is not "Barbell Bench Press": '||x);
  x := pg_temp.v('(select match||''/''||coalesce(exercise_id::text,''-'')||''/''||candidates from public.exercise_name_resolution(''zq twin''))');
  perform pg_temp.ok('ID04', x = 'ambiguous_exact/-/2', 'two library rows named "Zq Twin" -> NULL: '||x);
  x := pg_temp.v('(select match||''/''||coalesce(exercise_id::text,''-'')||''/''||candidates from public.exercise_name_resolution(''ZQ NORM TWIN''))');
  perform pg_temp.ok('ID05', x = 'ambiguous_normalised/-/2', 'two rows normalising alike -> NULL: '||x);
  x := pg_temp.v('(select match||''/''||exercise_id from public.exercise_name_resolution(''zq exact''))');
  perform pg_temp.ok('ID06', x = 'exact/e2200000-0000-0000-0000-00000000d005',
    'an exact match wins over a normalised one ("Zq Exact" beside "Zq-Exact"): '||x);
  x := pg_temp.v('public.resolve_library_exercise(''Zq Private Move'')');
  perform pg_temp.ok('ID07', x = '<null>', 'a coach-private exercise is not resolvable by name: '||x);
  x := pg_temp.v(format('public.resolve_library_exercise_ref(%L, ''anything'')', GOB::text)) || '|' ||
       pg_temp.v('public.resolve_library_exercise_ref(''ch4'', ''Push-Up'')');
  perform pg_temp.ok('ID08', x = GOB||'|'||PUSH, 'a library uuid ref wins; a non-library ref falls back to the name: '||x);
  x := pg_temp.val_as(C, 'public.resolve_library_exercise(''Push-Up'')');
  perform pg_temp.ok('ID09', x = PUSH::text, 'callable by a signed-in member: '||x);

  -- ── SL: the set-log key, written the app's way (workout_service.dart _writeSetLog) ──────
  r := pg_temp.run_as(C, format(ins, S, C, 'Push Up', 'ex-push-up-0', 1, 20, true, 'sl:1'));
  x := pg_temp.v(format(key_of, 'sl:1'));
  perform pg_temp.ok('SL01', r = 'ok/n=1' and x = PUSH::text, 'instance-id exercise_id + "Push Up" -> push-up key: '||r||' '||x);
  r := pg_temp.run_as(C, format(ins, S, C, 'My goblet', GOB, 1, 20, true, 'sl:2'));
  x := pg_temp.v(format(key_of, 'sl:2'));
  perform pg_temp.ok('SL02', r = 'ok/n=1' and x = GOB::text, 'a library uuid in exercise_id is the key: '||r||' '||x);
  r := pg_temp.run_as(C, format(ins, S, C, 'Bench Press', 'ex-bench-press-1', 1, 20, true, 'sl:3'));
  x := pg_temp.v(format(key_of, 'sl:3'));
  perform pg_temp.ok('SL03', r = 'ok/n=1' and x = '<null>', 'an unresolved name still saves, key NULL: '||r||' '||x);
  r := pg_temp.run_as(C, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,set_id,library_exercise_id) values (%L,%L,''Squat thing'',1,5,10,''sl:4'',%L)', S, C, BACK));
  x := pg_temp.v(format(key_of, 'sl:4'));
  perform pg_temp.ok('SL04', r = 'ok/n=1' and x = BACK::text, 'a key the writer sends is kept: '||r||' '||x);
  r := pg_temp.run_as(C, format('insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,set_id,library_exercise_id) values (%L,%L,''Ghost'',1,5,10,''sl:5'',''e2200000-0000-0000-0000-00000000dead'')', S, C));
  select count(*) into n from public.workout_set_logs where set_id='sl:5';
  perform pg_temp.ok('SL05', r like '23503:%' and n = 0, 'a key naming no exercise is refused: '||r||' rows='||n);
  r := pg_temp.run_as(C, 'update public.workout_set_logs set reps=7 where set_id=''sl:1''');
  x := pg_temp.v(format(key_of, 'sl:1'));
  perform pg_temp.ok('SL06', r = 'ok/n=1' and x = PUSH::text, 'an update of reps keeps the key: '||r||' '||x);
  -- the app's update payload re-sends exercise_name + exercise_id unchanged
  r := pg_temp.run_as(C, 'update public.workout_set_logs set exercise_name=''Push Up'', exercise_id=''ex-push-up-0'', weight_kg=22 where set_id=''sl:1''');
  x := pg_temp.v(format(key_of, 'sl:1'));
  perform pg_temp.ok('SL07', r = 'ok/n=1' and x = PUSH::text, 'the app''s update-then-insert re-save keeps the key: '||r||' '||x);
  x := pg_temp.v('(select data_type from information_schema.columns where table_schema=''public'' and table_name=''workout_set_logs'' and column_name=''library_exercise_id'')');
  perform pg_temp.ok('SL08', x = 'uuid', 'workout_set_logs.library_exercise_id is a typed uuid: '||x);

  -- ── PR: personal records by key ───────────────────────────────────────────────────────
  -- (Romanian Deadlift: supports_pr_tracking is true on the seeded row; Push-Up's is false)
  perform pg_temp.run_as(C, format(ins, S, C, 'Romanian Deadlift', null, 1, 100, true, 'pr:1'));
  perform pg_temp.run_as(C, format(ins, S, C, 'romanian deadlift', 'ex-romanian-deadlift-0', 2, 90, true, 'pr:2'));
  execute format(prs, C) into n;
  perform pg_temp.run_as(C, format(ins, S, C, 'Romanian-Deadlift', null, 3, 110, true, 'pr:3'));
  execute format(prs, C) into m;
  perform pg_temp.ok('PR01', n = 0 and m = 1,
    '"Romanian-Deadlift" 110 beats "Romanian Deadlift" 100 -- one exercise across spellings (before '||n||', after '||m||')');
  x := pg_temp.v(format('(select data->>''exercise_id'' from public.notifications where recipient_id=%L and type=''pr_achieved'' order by created_at desc limit 1)', C));
  perform pg_temp.ok('PR02', x = RDL::text, 'the PR notification names the exercise key: '||x);
  -- re-save after the 2 h de-duplication window: not a new performance
  -- a record by any reading (same spelling as the 110): announced once, then re-saved later
  update public.notifications set created_at = now() - interval '3 hours' where recipient_id = C;
  perform pg_temp.run_as(C, format(ins, S, C, 'Romanian-Deadlift', null, 4, 120, true, 'pr:3b'));
  update public.notifications set created_at = now() - interval '3 hours' where recipient_id = C;
  execute format(prs, C) into n;
  r := pg_temp.run_as(C, 'update public.workout_set_logs set notes=''felt good'' where set_id=''pr:3b''');
  execute format(prs, C) into m;
  perform pg_temp.ok('PR03', r = 'ok/n=1' and n >= 1 and m = n,
    're-saving a record set after the 2 h window announces nothing again ('||n||' -> '||m||') '||r);
  -- legacy unkeyed rows of the same name count, once
  perform pg_temp.run_as(C, format(ins, S, C, 'Zq Twin', 'e2200000-0000-0000-0000-00000000d001', 4, 100, true, 'pr:4'));
  perform pg_temp.run_as(C, format(ins, S, C, 'Zq Twin', null, 5, 150, true, 'pr:5'));
  x := pg_temp.v(format(key_of, 'pr:5'));
  update public.notifications set created_at = now() - interval '3 hours' where recipient_id = C;  -- past the 2 h de-dup
  execute format(prs, C) into n;
  perform pg_temp.run_as(C, format(ins, S, C, 'Zq Twin', 'e2200000-0000-0000-0000-00000000d001', 6, 140, true, 'pr:6'));
  execute format(prs, C) into m;
  perform pg_temp.ok('PR04', x = '<null>' and m = n,
    'a keyed 140 does not beat the unkeyed 150 of the same name (key of 150: '||x||', '||n||' -> '||m||')');
  -- the keyed row's PR flag is read even when the name only normalises to it
  perform pg_temp.run_as(C, format(ins, S, C, 'zq nopr', null, 7, 50, true, 'pr:7'));
  execute format(prs, C) into n;
  perform pg_temp.run_as(C, format(ins, S, C, 'zq nopr', null, 8, 70, true, 'pr:8'));
  execute format(prs, C) into m;
  perform pg_temp.ok('PR05', m = n, 'supports_pr_tracking=false on "Zq-NoPR" suppresses "zq nopr" ('||n||' -> '||m||')');
  -- an unconfirmed set is not a record (190, kept)
  execute format(prs, C) into n;
  perform pg_temp.run_as(C, format(ins, S, C, 'Romanian Deadlift', null, 9, 500, false, 'pr:9'));
  execute format(prs, C) into m;
  perform pg_temp.ok('PR06', m = n, 'an unconfirmed 500 kg set announces nothing ('||n||' -> '||m||')');
  -- deleting a library row: history stays, the key goes, nothing is re-announced
  perform pg_temp.run_as(C, format(ins, S, C, 'Zq Coach Own', 'e2200000-0000-0000-0000-00000000d009', 10, 50, true, 'pr:10'));
  perform pg_temp.run_as(C, format(ins, S, C, 'Zq Coach Own', 'e2200000-0000-0000-0000-00000000d009', 11, 60, true, 'pr:11'));
  x := pg_temp.v(format(key_of, 'pr:11'));
  update public.notifications set created_at = now() - interval '3 hours' where recipient_id = C;
  execute format(prs, C) into n;
  r := pg_temp.run_as(K, 'delete from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d009''');
  execute format(prs, C) into m;
  perform pg_temp.ok('PR07', x = 'e2200000-0000-0000-0000-00000000d009' and r = 'ok/n=1' and m = n
      and pg_temp.v(format(key_of, 'pr:11')) = '<null>'
      and (select count(*) from public.workout_set_logs where set_id in ('pr:10','pr:11')) = 2,
    'coach deletes its exercise: logs kept, key cleared, no re-announcement ('||x||' '||r||' '||n||' -> '||m||')');

  -- ── PX: prescriptions and the generator ───────────────────────────────────────────────
  insert into public.workout_programs(id,coach_id,name,is_template) values
    ('e2200000-0000-0000-0000-00000000f0b1',K,'Fixture program',false);
  r := pg_temp.svc($q$insert into public.program_workouts(id,program_id,week_number,day_of_week,title,exercises) values
    ('e2200000-0000-0000-0000-00000000f1b1','e2200000-0000-0000-0000-00000000f0b1',1,'Monday','Day A',
     '[{"name":"Push Up","sets":3,"reps":10},{"name":"Bench Press","sets":3,"reps":8},
       {"name":"Goblet Squat","sets":3,"reps":10,"exercise_id":"ch1"}]'::jsonb)$q$);
  select exercises into j from public.program_workouts where id='e2200000-0000-0000-0000-00000000f1b1';
  perform pg_temp.ok('PX01', r = 'ok/n=1' and j->0->>'exercise_id' = PUSH::text,
    'a prescribed "Push Up" carries the push-up key: '||r||' '||coalesce(j->0->>'exercise_id','<none>'));
  perform pg_temp.ok('PX02', j is not null and not (j->1 ? 'exercise_id') and j->2->>'exercise_id' = 'ch1',
    'unresolved stays without a key; an existing exercise_id is untouched: '||coalesce((j->1)::text,'')||' '||coalesce(j->2->>'exercise_id','<none>'));
  x := pg_temp.v('(select public.is_canonical_exercise_prescription(exercises) from public.program_workouts where id=''e2200000-0000-0000-0000-00000000f1b1'')');
  perform pg_temp.ok('PX03', x = 'true', 'the keyed prescription is still canonical (119): '||x);
  -- the generator's 30 names: 20 keyed, the 10 content gaps exactly
  x := pg_temp.v($q$(select string_agg(nm, ',' order by nm) from (
        select distinct e->>'name' nm from
          (values ('full_body'),('upper'),('lower'),('push'),('pull'),('legs'),('other')) f(focus),
          (values (true),(false)) h(home),
          lateral jsonb_array_elements(public._plan_day_exercises(f.focus, h.home, 10, 90)) e
        where nullif(e->>'exercise_id','') is null) q)$q$);
  perform pg_temp.ok('PX04', x = 'Barbell Squat,Bench Press,Bent-Over Row,Bicep Curl,Bodyweight Squat,Calf Raise,Dip,Incline DB Press,Leg Curl,Single-Leg RDL',
    'generator names without a library row (content gaps): '||x);
  x := pg_temp.v($q$(select count(distinct e->>'name')||'/'||count(distinct e->>'exercise_id') from
          (values ('full_body'),('upper'),('lower'),('push'),('pull'),('legs'),('other')) f(focus),
          (values (true),(false)) h(home),
          lateral jsonb_array_elements(public._plan_day_exercises(f.focus, h.home, 10, 90)) e
        where nullif(e->>'exercise_id','') is not null)$q$);
  perform pg_temp.ok('PX05', x = '20/20', 'generator names carrying a key / distinct keys: '||x);
  r := pg_temp.run_as(G, 'select public.generate_client_plan()');
  x := pg_temp.v(format($q$(select count(*) filter (where nullif(e->>'exercise_id','') is not null)||'/'||
          count(*) filter (where public.exercise_name_key(e->>'name') not in
            ('barbellsquat','benchpress','bentoverrow','bicepcurl','bodyweightsquat','calfraise','dip',
             'inclinedbpress','legcurl','singlelegrdl'))||'/'||count(*)
        from public.workout_program_assignments a join public.program_workouts pw on pw.program_id=a.program_id,
        lateral jsonb_array_elements(pw.exercises) e where a.client_id=%L and a.status='active')$q$, G));
  perform pg_temp.ok('PX06', r = 'ok/n=1' and split_part(x,'/',1) = split_part(x,'/',2)
      and split_part(x,'/',1) not in ('', '0'),
    'generate_client_plan(): every resolvable day exercise carries its key (keyed/resolvable/total '||x||') '||r);

  -- ── BF: the backfill of legacy rows (loaded before 227 by the .sh) ────────────────────
  if exists (select 1 from information_schema.tables where table_schema='e227_fixture' and table_name='baseline') then
    x := pg_temp.v(format(key_of, 'ex-push-up-0:s1'));
    perform pg_temp.ok('BF01', x = PUSH::text, 'legacy "Push Up" + instance id -> push-up key: '||x);
    x := pg_temp.v(format(key_of, 'ex-bench-press-1:s1'));
    perform pg_temp.ok('BF02', x = '<null>', 'legacy "Bench Press" stays unkeyed (counted): '||x);
    x := pg_temp.v(format(key_of, 'ex-goblet-2:s1'));
    perform pg_temp.ok('BF03', x = GOB::text, 'legacy library uuid in exercise_id -> that key: '||x);
    select exercises into j from public.program_workouts where id='e2200000-0000-0000-0000-00000000f1b2';
    perform pg_temp.ok('BF04', j->0->>'exercise_id' = PUSH::text and not (j->1 ? 'exercise_id')
        and j->2->>'exercise_id' = 'ch-legacy',
      'legacy prescription: keyed / unresolved left / existing id untouched: '||coalesce(j::text,'<none>'));
    execute format(prs, L) into n;
    perform pg_temp.ok('BF05', n::text = (select b.v from e227_fixture.baseline b where b.k='pr_notifications'),
      'the backfill announced no records ('||n||')');
    x := pg_temp.v($q$(select string_agg(source||':'||state||'='||n, ' ' order by source, state) from public.exercise_identity_coverage())$q$);
    perform pg_temp.ok('BF06', x like '%set_logs:keyed=%' and x like '%set_logs:none=%' and x like '%prescriptions:keyed=%',
      'coverage counts keyed and unresolved references: '||x);
    x := pg_temp.val_as(C, '(select count(*) from public.exercise_identity_coverage())');
    perform pg_temp.ok('BF07', x like 'ERR:42501%', 'coverage is admin-only: '||x);
  end if;

  -- ── RV: content review ────────────────────────────────────────────────────────────────
  insert into public.custom_exercises(id,coach_id,name,slug,visibility,submission_status,instructions) values
    ('e2200000-0000-0000-0000-00000000d010',K,'Zq Coach Draft','zq-coach-draft','private',null,'{"step one"}');
  r := pg_temp.run_as(K, 'update public.custom_exercises set content_status=''approved'' where id=''e2200000-0000-0000-0000-00000000d010''');
  x := pg_temp.v('(select content_status from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d010'')');
  perform pg_temp.ok('RV01', r like '42501:%' and x = 'draft', 'a coach cannot approve its own content: '||r||' '||x);
  r := pg_temp.run_as(K, 'update public.custom_exercises set human_reviewed=true where id=''e2200000-0000-0000-0000-00000000d010''');
  x := pg_temp.v('(select human_reviewed from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d010'')');
  perform pg_temp.ok('RV02', r like '42501:%' and x = 'false', 'a coach cannot mark its own content human-reviewed: '||r||' '||x);
  r := pg_temp.run_as(K, format('update public.custom_exercises set last_reviewed_by=%L, last_reviewed_at=now() where id=''e2200000-0000-0000-0000-00000000d010''', K));
  x := pg_temp.v('(select coalesce(last_reviewed_by::text,''-'') from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d010'')');
  perform pg_temp.ok('RV03', r like '42501:%' and x = '-', 'a coach cannot forge a reviewer: '||r||' '||x);
  r := pg_temp.run_as(K, format('insert into public.custom_exercises(coach_id,name,slug,content_status) values (%L,''Zq Born Approved'',''zq-born-approved'',''published'')', K));
  select count(*) into n from public.custom_exercises where slug='zq-born-approved';
  perform pg_temp.ok('RV04', r like '42501:%' and n = 0, 'a coach cannot insert content already published: '||r||' rows='||n);
  r := pg_temp.run_as(K, 'update public.custom_exercises set description=''my words'' where id=''e2200000-0000-0000-0000-00000000d010''');
  perform pg_temp.ok('RV05', r = 'ok/n=1', 'positive control: a coach still edits its own exercise: '||r);
  -- RV17-RV20 (Phase 6 WP2: integrated mutants M14/M15/M16 survived). 226 already stops a COACH, and
  -- RLS gives a content editor no direct UPDATE (editors use the review RPCs). An ADMIN can write the
  -- row directly and passes 226 -- so 228's own guarantee (approval only through a recorded review)
  -- is exercised on the admin's direct writes, one review field at a time.
  insert into public.custom_exercises(id,coach_id,name,slug,visibility,submission_status,instructions) values
    ('e2200000-0000-0000-0000-00000000d0e1',null,'Zq Platform Draft','zq-platform-draft','global','approved','{"step one"}');
  r := pg_temp.run_as(A, 'update public.custom_exercises set description=''editor words'' where id=''e2200000-0000-0000-0000-00000000d0e1''');
  perform pg_temp.ok('RV20', r = 'ok/n=1', 'positive control: an admin edits a platform exercise directly (so RV17/RV18 reach the review gate): '||r);
  r := pg_temp.run_as(A, 'update public.custom_exercises set human_reviewed=true where id=''e2200000-0000-0000-0000-00000000d0e1''');
  x := pg_temp.v('(select human_reviewed from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d0e1'')');
  perform pg_temp.ok('RV17', r like '42501:exercise content is approved only by a recorded human review%' and x = 'false', 'an admin cannot mark content human-reviewed except through a recorded review: '||r||' '||x);
  r := pg_temp.run_as(A, format('update public.custom_exercises set last_reviewed_by=%L, last_reviewed_at=now() where id=''e2200000-0000-0000-0000-00000000d0e1''', A));
  x := pg_temp.v('(select coalesce(last_reviewed_by::text,''-'') from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d0e1'')');
  perform pg_temp.ok('RV18', r like '42501:exercise content is approved only by a recorded human review%' and x = '-', 'an admin cannot stamp a reviewer except through a recorded review: '||r||' '||x);
  -- the admin's OWN row (RLS refuses an admin's direct platform insert, so only this path reaches 228's insert gate)
  r := pg_temp.run_as(A, format('insert into public.custom_exercises(coach_id,name,slug,content_status,visibility) values (%L,''Zq Editor Born Published'',''zq-editor-born-published'',''published'',''private'')', A));
  select count(*) into n from public.custom_exercises where slug='zq-editor-born-published';
  perform pg_temp.ok('RV19', r like '42501:exercise content is approved only by a recorded human review%' and n = 0, 'an admin cannot insert content already published (no recorded review): '||r||' rows='||n);
  -- the enrich function's path (service role): >90 confidence used to write 'approved'
  r := pg_temp.run_service(format('update public.custom_exercises set instructions=''{"ai"}'', ai_confidence=95, content_status=''approved'' where id=%L', BACK));
  x := pg_temp.v(format('(select content_status from public.custom_exercises where id=%L)', BACK));
  perform pg_temp.ok('RV06', r like '42501:%' and x <> 'approved', 'the service role cannot auto-approve AI text: '||r||' '||x);
  r := pg_temp.run_service('update public.custom_exercises set instructions=''{"ai draft"}'', ai_confidence=95, content_status=''under_review'' where id=''e2200000-0000-0000-0000-00000000d005''');
  perform pg_temp.ok('RV07', r = 'ok/n=1', 'positive control: AI text lands as under_review: '||r);
  -- a recorded decision
  x := pg_temp.val_as(E, 'public.record_exercise_review(''e2200000-0000-0000-0000-00000000d005'', ''approved'', ''checked against source'')');
  r := pg_temp.v(format($q$exists (select 1 from public.custom_exercises where id='e2200000-0000-0000-0000-00000000d005'
                   and content_status='approved' and human_reviewed and last_reviewed_by=%L)
      and exists (select 1 from public.exercise_review_decisions d where d.id::text = %L and d.reviewer_id=%L
                   and d.from_status='under_review' and d.to_status='approved'
                   and d.note='checked against source' and 'instructions' = any(d.fields_present)
                   and d.content_md5 is not null)$q$, E, x, E));
  perform pg_temp.ok('RV08', x ~ '^[0-9a-f-]{36}$' and r = 'true',
    'an editor''s approval is recorded with reviewer, from/to, fields, note: '||x);
  r := pg_temp.run_as(E, 'select public.review_exercise_content(''e2200000-0000-0000-0000-00000000d006'', ''needs_revision'')');
  x := pg_temp.v(format($q$(select count(*) from public.exercise_review_decisions where exercise_id='e2200000-0000-0000-0000-00000000d006'
     and to_status='needs_revision' and reviewer_id=%L)$q$, E));
  perform pg_temp.ok('RV09', r = 'ok/n=1' and x = '1', 'the existing RPC (083 signature) records its decision too: '||r||' rows='||x);
  x := pg_temp.val_as(K, 'public.record_exercise_review(''e2200000-0000-0000-0000-00000000d010'', ''approved'', null)');
  r := pg_temp.v('(select count(*) from public.exercise_review_decisions where exercise_id=''e2200000-0000-0000-0000-00000000d010'')');
  perform pg_temp.ok('RV10', x like 'ERR:42501%' and r = '0', 'a coach cannot record a review: '||x||' rows='||r);
  r := pg_temp.run_as(E, format('insert into public.exercise_review_decisions(exercise_name,reviewer_id,to_status,content_md5) values (''x'',%L,''approved'',''x'')', E));
  x := pg_temp.run_as(A, 'delete from public.exercise_review_decisions');
  x2 := pg_temp.v('(select count(*) from public.exercise_review_decisions)');
  m := case when x2 ~ '^[0-9]+$' then x2::int else -1 end;
  perform pg_temp.ok('RV11', r like '42501:%' and (x like '42501:%' or x = 'ok/n=0') and m >= 2,
    'the decision audit is append-only through the RPC: insert '||r||', delete '||x||', rows='||m);
  -- readiness
  x := pg_temp.val_as(K, '(select count(*) from public.exercise_content_readiness())');
  perform pg_temp.ok('RV12', x like 'ERR:42501%', 'readiness is for content editors only: '||x);
  x := pg_temp.val_as(E, '(select review_state from public.exercise_content_readiness() where exercise_id=''e2200000-0000-0000-0000-00000000d005'')');
  perform pg_temp.ok('RV13', x = 'reviewed', 'the approved exercise reads as reviewed: '||x);
  r := pg_temp.run_as(A, 'update public.custom_exercises set instructions=''{"edited after review"}'' where id=''e2200000-0000-0000-0000-00000000d005''');
  x := pg_temp.val_as(E, '(select review_state from public.exercise_content_readiness() where exercise_id=''e2200000-0000-0000-0000-00000000d005'')');
  perform pg_temp.ok('RV14', r = 'ok/n=1' and x = 'reviewed_changed_since', 'content edited after the review is flagged: '||r||' '||x);
  x := pg_temp.val_as(E, format('(select review_state||''/''||has_instructions from public.exercise_content_readiness() where exercise_id=%L)', BACK));
  perform pg_temp.ok('RV15', x = 'unreviewed_marked_published/true',
    '083 marked seeded rows "published" with no human review; readiness says so: '||x);
  x := pg_temp.val_as(E, '(select count(*)||''/''||count(*) filter (where total = reviewed + seeded + missing) from public.exercise_content_readiness_summary(false))');
  perform pg_temp.ok('RV16', x = '10/10', 'the summary has 10 fields and each adds up: '||x);

  -- ── VW: one readability rule (230) ────────────────────────────────────────────────────
  x := pg_temp.val_as(C, '(select count(*)||''/''||coalesce(max(description),''-'') from public.exercises where id=''e2200000-0000-0000-0000-00000000d020'')');
  perform pg_temp.ok('VW01', x = '0/-', 'R3-3: another coach''s private draft is not readable through the exercises view: '||x);
  x := pg_temp.val_as(C, format('(select count(*) from public.exercises where id=%L)', PUSH));
  perform pg_temp.ok('VW02', x = '1', 'positive control: the published library reads through the view: '||x);
  x := pg_temp.val_as(K2, '(select count(*) from public.exercises where id=''e2200000-0000-0000-0000-00000000d020'')')
       || '/' || pg_temp.val_as(E, '(select count(*) from public.exercises where id=''e2200000-0000-0000-0000-00000000d020'')');
  perform pg_temp.ok('VW03', x = '1/1', 'the owner and a content editor still read it through the view (owner/editor): '||x);
  r := pg_temp.run_service('update public.exercises set ai_confidence=10 where id=''e2200000-0000-0000-0000-00000000d020''');
  perform pg_temp.ok('VW04', r = 'ok/n=1', 'the service role (enrich functions) still reads and updates through the view: '||r);
  x := pg_temp.val_as(C, '(select count(*) from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d021'')') || '/' ||
       pg_temp.val_as(C, '(select count(*) from public.exercise_media where exercise_id=''e2200000-0000-0000-0000-00000000d021'')') || '/' ||
       pg_temp.val_as(C, '(select count(*) from public.exercise_tags where exercise_id=''e2200000-0000-0000-0000-00000000d021'')');
  perform pg_temp.ok('VW05', x = '1/1/1', 'R3-16: a coach''s client sees its team exercise AND its media and tags (row/media/tags): '||x);
  x := pg_temp.val_as(MEMB, '(select count(*) from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d021'')') || '/' ||
       pg_temp.val_as(MEMB, '(select count(*) from public.exercise_media where exercise_id=''e2200000-0000-0000-0000-00000000d021'')') || '/' ||
       pg_temp.val_as(MEMB, '(select count(*) from public.exercises where id=''e2200000-0000-0000-0000-00000000d021'')');
  perform pg_temp.ok('VW06', x = '0/0/0', 'a member who is not that coach''s client sees none of it (row/media/view): '||x);
  x := pg_temp.val_as(A, '(select count(*) from public.custom_exercises where id=''e2200000-0000-0000-0000-00000000d020'')');
  perform pg_temp.ok('VW07', x = '1', 'positive control: an admin still reads a private exercise: '||x);
  x := pg_temp.val_as(C, '(select count(*) from public.rank_exercises(''{}''::jsonb, 50) r where r.exercise_id=''e2200000-0000-0000-0000-00000000d020'')');
  perform pg_temp.ok('VW08', x = '0', 'R3-15: rank_exercises does not return another coach''s private exercise: '||x);
  x := pg_temp.val_as(K2, '(select count(*) from public.rank_exercises(''{}''::jsonb, 50) r where r.exercise_id=''e2200000-0000-0000-0000-00000000d020'')');
  perform pg_temp.ok('VW09', x = '1', 'positive control: its owner still ranks it: '||x);
  x := pg_temp.val_as(C, '(public.movement_graph(''e2200000-0000-0000-0000-00000000d020'')->>''node'') is null');
  perform pg_temp.ok('VW10', x = 'true', 'R3-15: movement_graph of an unreadable exercise is empty: '||x);
  x := pg_temp.val_as(C, 'jsonb_array_length(public.movement_graph(''e2200000-0000-0000-0000-00000000d005'')->''relationships'')')
       || '/' || pg_temp.val_as(K2, 'jsonb_array_length(public.movement_graph(''e2200000-0000-0000-0000-00000000d005'')->''relationships'')');
  perform pg_temp.ok('VW11', x = '0/1', 'an edge to an unreadable exercise is dropped (member/owner of the target): '||x);
  x := pg_temp.val_as(C, $q$(public.validate_week('[["e2200000-0000-0000-0000-00000000d020"],["e2200000-0000-0000-0000-00000000d020"]]'::jsonb)->>'spinal_days')$q$)
       || '/' || pg_temp.val_as(K2, $q$(public.validate_week('[["e2200000-0000-0000-0000-00000000d020"],["e2200000-0000-0000-0000-00000000d020"]]'::jsonb)->>'spinal_days')$q$);
  perform pg_temp.ok('VW12', x = '0/2', 'R3-15: validate_week ignores an unreadable id (member/owner): '||x);

  -- ── SG: platform slugs ────────────────────────────────────────────────────────────────
  r := pg_temp.svc('insert into public.custom_exercises(coach_id,name,slug,visibility,submission_status) values (null,''Push-Up copy'',''push-up'',''global'',''approved'')');
  select count(*) into n from public.custom_exercises where slug='push-up' and coach_id is null;
  perform pg_temp.ok('SG01', r like '23505:%' and n = 1, 'a second platform row cannot take a platform slug: '||r||' rows='||n);
  -- a missing slug is not a duplicate: two platform rows without one are still accepted
  -- (requiring a slug is an owner decision; storage_publish_210's fixture writes one without)
  r := pg_temp.svc('insert into public.custom_exercises(coach_id,name,slug) values (null,''No slug 1'',null),(null,''No slug 2'',null)');
  perform pg_temp.ok('SG02', r = 'ok/n=2', 'positive control: platform rows without a slug are not refused: '||r);
  r := pg_temp.run_as(K, format('insert into public.custom_exercises(coach_id,name,slug) values (%L,''Push-Up'',''push-up'')', K));
  perform pg_temp.ok('SG03', r = 'ok/n=1', 'positive control: a coach''s copy may share a platform slug: '||r);
end
$t$;

select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
rollback;
