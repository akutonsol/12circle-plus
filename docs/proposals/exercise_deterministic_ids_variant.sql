-- PROPOSAL / VARIANT (not a migration; nothing applies it). Deterministic ids for platform
-- exercises -- OD-34 sub-decision "deterministic seed ids". Run on a LOOPBACK replay built
-- through 223:
--   psql -h 127.0.0.1 -p 55433 -U postgres -X -tA -f docs/proposals/exercise_deterministic_ids_variant.sql <db>
-- One transaction, always ROLLED BACK. It MEASURES what each variant would touch.
--
-- WHY A VARIANT. Seeds 063-073 insert platform rows with gen_random_uuid(), so each environment
-- has different ids for the same exercise. 220 keys references by custom_exercises.id within an
-- environment and 222 makes the platform SLUG the portable key -- that is enough for every
-- cross-environment use found (SQL generators and seeds resolve slug -> id at run time).
-- Making the ids THEMSELVES equal everywhere means changing ids that data already points at:
--   * 13 child tables reference custom_exercises(id) with no ON UPDATE CASCADE;
--   * workout_set_logs.library_exercise_id (220) and .exercise_id (text), program_workouts
--     .exercises[*].exercise_id (jsonb text), notifications.data->>'exercise_id', the app's
--     local snapshots (workout_sessions.workout_snapshot) all hold ids as values.
-- That rewrite of live references is an owner decision.
--
-- THE KEY: a UUIDv3 (RFC 4122, MD5) of the slug in a fixed namespace -- the same slug gives the
-- same id in every environment. Namespace: 5f0f3b7e-6c2b-4c4e-9a0a-12c1e0000001 (arbitrary, fixed).
--
-- VARIANT A (non-destructive, proposed default): new platform rows only. seed_exercise inserts a
--   NEW platform row with id = exercise_seed_uuid(slug); existing rows keep their ids. Fresh
--   environments (a new replay, a new project) then agree; QA/prod keep today's ids. Cost: two
--   kinds of platform id coexist until a re-key (if ever).
-- VARIANT B (re-key, destructive): every platform row whose id differs from exercise_seed_uuid
--   (slug) is re-keyed: child FKs re-pointed, text/jsonb references rewritten, in one
--   transaction. Refused when any reference sits outside the tables it knows how to rewrite.
--   Cost: a large write on QA/prod and any cached id in an installed app goes stale.
-- VARIANT C: leave ids alone (slug is the portable key). Cost: none now; exports must carry slugs.

\set ON_ERROR_STOP on
begin;

create or replace function pg_temp.exercise_seed_uuid(p_slug text) returns uuid
language sql immutable as $$
  select (substr(h,1,8)||'-'||substr(h,9,4)||'-3'||substr(h,14,3)||'-'
          ||to_hex((get_byte(decode(substr(h,17,2),'hex'),0) & 63) | 128)||substr(h,19,2)||'-'
          ||substr(h,21,12))::uuid
    from (select md5(decode(replace('5f0f3b7e-6c2b-4c4e-9a0a-12c1e0000001','-',''),'hex')
                     || convert_to(p_slug,'UTF8')) h) x;
$$;

-- What variant B would have to touch here.
select 'platform rows', count(*) from public.custom_exercises where coach_id is null;
select 'platform rows whose id differs from the seed uuid', count(*)
  from public.custom_exercises where coach_id is null and id <> pg_temp.exercise_seed_uuid(slug);
select 'child-table rows pointing at platform rows (7 of the 13 FK tables, a lower bound)', sum(n) from (
  select count(*) n from public.exercise_muscles m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null
  union all select count(*) from public.exercise_equipment m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null
  union all select count(*) from public.exercise_tags m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null
  union all select count(*) from public.exercise_media m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null
  union all select count(*) from public.exercise_analytics m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null
  union all select count(*) from public.exercise_intelligence m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null
  union all select count(*) from public.coach_exercise_media m join public.custom_exercises c on c.id=m.exercise_id and c.coach_id is null) q;
select 'set logs keyed to platform rows', count(*) from public.workout_set_logs l
  join public.custom_exercises c on c.id = l.library_exercise_id and c.coach_id is null;
select 'prescription elements keyed to platform rows', count(*) from public.program_workouts pw,
  jsonb_array_elements(case when jsonb_typeof(pw.exercises)='array' then pw.exercises else '[]' end) e
  join public.custom_exercises c on c.id::text = e->>'exercise_id' and c.coach_id is null;
select 'deterministic id of push-up (same in every environment)', pg_temp.exercise_seed_uuid('push-up');

rollback;
