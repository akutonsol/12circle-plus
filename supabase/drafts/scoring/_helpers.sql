-- Shared helpers for the scoring draft harnesses (included with \i). LOOPBACK only.
\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated, anon;
create function pg_temp.run_as(u uuid, stmt text, hdr text default null) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  perform set_config('request.headers', coalesce(hdr, '{}'), true);
  set local role authenticated;
  begin execute stmt into r; r := 'ok:'||coalesce(r,'null');
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.headers', '', true);
  return r;
end $$;
create function pg_temp.run_anon(stmt text) returns text language plpgsql as $$
declare r text;
begin
  set local role anon;
  begin execute stmt into r; r := 'ok:'||coalesce(r,'null');
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  reset role;
  return r;
end $$;
create function pg_temp.act(u uuid, a text, ref text default null) returns text language sql as $$
  select pg_temp.run_as(u, format('select public.award_action(%L,%L)::text', a, ref))
$$;
create function pg_temp.life(u uuid) returns int language sql as $$
  select coalesce((select lifetime_score from public.user_scores where user_id = u), 0)
$$;
do $g$ begin execute 'grant execute on function gen_random_bytes(integer) to authenticated'; exception when others then null; end $g$;
-- Fixtures: M member (client of K, pays K), K coach, K2 coach (unpaid), A admin
insert into auth.users(id,email) values
  ('a4000000-0000-0000-0000-0000000000a1','d-member@local'),
  ('a4000000-0000-0000-0000-0000000000c1','d-coach@local'),
  ('a4000000-0000-0000-0000-0000000000c2','d-coach2@local'),
  ('a4000000-0000-0000-0000-0000000000ad','d-admin@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach' where id in ('a4000000-0000-0000-0000-0000000000c1','a4000000-0000-0000-0000-0000000000c2');
update public.user_profiles set role='admin' where id='a4000000-0000-0000-0000-0000000000ad';
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values
  ('a4000000-0000-0000-0000-0000000000c1','a4000000-0000-0000-0000-0000000000a1','active','coach');
