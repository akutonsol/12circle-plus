-- Legacy data for the 220 backfill rows (BF*) of exercise_identity_220_222_replay.sql.
-- LOCAL REPLAY only. Loaded by exercise_identity_220_222_replay.sh --build on a scratch replay
-- built through 219 (i.e. BEFORE 220-222 are applied), and COMMITTED there, so the backfill in
-- 220 meets rows written the way the app writes them today: a name, and an `exercise_id` that
-- is an instance id, a library uuid, or absent.
\set ON_ERROR_STOP on
begin;
create schema if not exists e220_fixture;
create table if not exists e220_fixture.baseline(k text primary key, v text);

insert into auth.users(id,email) values
  ('e2200000-0000-0000-0000-0000000000b2','e220-legacy@local')
on conflict (id) do nothing;

insert into public.workout_sessions(id,user_id,workout_title,status) values
  ('e2200000-0000-0000-0000-00000000a5b2','e2200000-0000-0000-0000-0000000000b2','Legacy day','in_progress')
on conflict (id) do nothing;

-- the app's shapes: instance id as exercise_id; a library uuid as exercise_id; no exercise_id
insert into public.workout_set_logs(id,session_id,user_id,exercise_name,exercise_id,set_number,reps,weight_kg,completed,set_id) values
  ('e2200000-0000-0000-0000-0000000001b1','e2200000-0000-0000-0000-00000000a5b2','e2200000-0000-0000-0000-0000000000b2',
   'Push Up','ex-push-up-0',1,10,20,true,'ex-push-up-0:s1'),
  ('e2200000-0000-0000-0000-0000000001b2','e2200000-0000-0000-0000-00000000a5b2','e2200000-0000-0000-0000-0000000000b2',
   'Bench Press','ex-bench-press-1',1,8,60,true,'ex-bench-press-1:s1'),
  ('e2200000-0000-0000-0000-0000000001b3','e2200000-0000-0000-0000-00000000a5b2','e2200000-0000-0000-0000-0000000000b2',
   'My goblet',(select id::text from public.custom_exercises where slug='goblet-squat' and coach_id is null),1,10,24,true,'ex-goblet-2:s1'),
  ('e2200000-0000-0000-0000-0000000001b4','e2200000-0000-0000-0000-00000000a5b2','e2200000-0000-0000-0000-0000000000b2',
   'Push-Up',null,2,10,30,true,'ex-push-up-0:s2')
on conflict (id) do nothing;

insert into public.workout_programs(id,coach_id,name,is_template) values
  ('e2200000-0000-0000-0000-00000000f0b2',null,'Legacy program',false)
on conflict (id) do nothing;
insert into public.program_workouts(id,program_id,week_number,day_of_week,title,exercises) values
  ('e2200000-0000-0000-0000-00000000f1b2','e2200000-0000-0000-0000-00000000f0b2',1,'Monday','Legacy day',
   '[{"name":"Push Up","sets":3,"reps":10},
     {"name":"Bench Press","sets":3,"reps":8},
     {"name":"Lat Pulldown","sets":3,"reps":10,"exercise_id":"ch-legacy"}]'::jsonb)
on conflict (id) do nothing;

insert into e220_fixture.baseline values
  ('pr_notifications', (select count(*)::text from public.notifications
                         where recipient_id='e2200000-0000-0000-0000-0000000000b2' and type='pr_achieved'))
on conflict (k) do update set v = excluded.v;
commit;
