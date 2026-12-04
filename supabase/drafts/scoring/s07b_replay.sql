-- PROV-WORKOUT-LOGS-SESSIONLESS-B (draft) rows. Run on 000-240 (+ the variant, or not: -v variant=A|B). ROLLED BACK.
\ir _helpers.sql
select set_config('s07.variant', :'variant', true);
do $$
declare
  M constant uuid := 'a4000000-0000-0000-0000-0000000000a1';
  r text; r2 text; n int;
begin
  r := pg_temp.run_as(M, $q$insert into public.workout_logs(user_id,workout_title,duration_minutes) values (auth.uid(),'Fake',60) returning 1$q$);
  insert into res values ('SL01 a member with no open session files a log: variant A keeps it, variant B refuses it',
    case current_setting('s07.variant') when 'B' then r like '42501%' else r = 'ok:1' end, current_setting('s07.variant')||': '||r);
  insert into public.workout_sessions(user_id,workout_id,workout_title,status,started_at) values (M,'wk','Legs','in_progress',now()-interval '10 minutes');
  r := pg_temp.run_as(M, $q$insert into public.workout_logs(user_id,workout_title,duration_minutes) values (auth.uid(),'Legs',10) returning (session_id is not null)::text$q$);
  insert into res values ('SL02 the app''s finish (an open session) files its bound log in both variants', r = 'ok:true', r);
end $$;
select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
