-- PROV-SCORING-B (draft) rows. Run on 000-240 + A v4 + B. ROLLED BACK.
\ir _helpers.sql
do $$
declare
  M constant uuid := 'a4000000-0000-0000-0000-0000000000a1';
  r text; r2 text;
begin
  r  := pg_temp.run_as(M, format($q$select public.award_points('nutrition','protein_goal',15,null,null,%L)::text$q$, 'protein:'||to_char((now() at time zone 'UTC')::date,'YYYY-MM-DD')));
  r2 := pg_temp.run_as(M, $q$select public.penalize_points('workouts','idle_penalty',5,null)::text$q$);
  insert into res values ('BV01 B: a member can no longer call award_points / penalize_points', r like '42501%' and r2 like '42501%', r||' / '||r2);
  r  := pg_temp.act(M,'protein_goal');
  r2 := pg_temp.run_as(M, $q$select public.penalize_action('idle_penalty')::text$q$);
  insert into res values ('BV02 B: award_action / penalize_action keep scoring (definer calls as owner)', r='ok:15' and r2='ok:5', r||' / '||r2);
  select string_agg(p.proname, ',') into r from pg_proc p join pg_namespace n on n.oid=p.pronamespace
   where n.nspname='public' and p.proname in ('award_points','penalize_points','award_action','penalize_action')
     and has_function_privilege('authenticated', p.oid, 'execute');
  insert into res values ('BV03 B: the only client-executable score writers are award_action and penalize_action', r in ('award_action,penalize_action','penalize_action,award_action'), r);
end $$;
select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
