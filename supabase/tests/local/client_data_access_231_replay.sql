-- Client-authored data access audit (Phase 5 WS3, migration 231).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
-- WHAT IT MEASURES. For every table, view, storage bucket and definer function through which a
-- coach (or a team lead, a vendor, another member) can read or write data authored by or about a
-- client, it asks the database -- as that actor, RLS on, JWT claims set -- how many of the
-- client's rows it can read, update and delete, and whether the app-shaped writes and RPCs work.
-- Every actor is a coach K_s paired with its own client C_s, where s is the relationship state:
--
--   A  active                         S  suspended (platform)          E  ended by the client
--   W  request withdrawn (pending ->   P  pending, client-initiated     Q  pending, coach-initiated
--      cancelled, never active)        R  rejected by the coach          N  no relationship at all
--
-- Every C_s row that carries a coach column names K_s (the client keyed it to that coach), so a
-- coach_id-keyed policy is exercised in every state.
--
-- WHAT IT ASSERTS (decision-free rules; the rest is printed as INFO|M|... matrix rows):
--   D1  a coach that never coached the client (P, Q, R, N) reads none of the client's
--       non-financial rows, through any table or function.
--   D2  a coach that is not the ACTIVE coach (S, E, W, P, Q, R, N) writes nothing of the
--       client's: no update, no delete, no app-shaped insert, no RPC write.
--   D3  goals: nobody re-homes a goal into another account (G01-G03).
--   D4  a weekly review never names, as its coach, someone who is not the subject or an active
--       coach of the subject (CR01-CR03).
--   D5  a team lead, a vendor and another member read none of a client's coaching data.
--   +   positive controls: the active coach still reads and writes what it is meant to.
-- WHAT IT LEAVES TO THE OWNER (OD-42): what an ENDED (E) or SUSPENDED (S) coach may still read of
-- the rows keyed to it. Printed as INFO; asserted only when the variant is named:
--   psql -v od42=none     (draft PROV_OD42_V2_no_access.sql applied)   S/E read nothing keyed
--   psql -v od42=history  (the candidate's behaviour, = draft V1)      S/E keep reading keyed rows
--   psql -v od42=v3       (draft PROV_OD42_V3_suspended_keeps_history.sql) S reads keyed rows, E none
-- W (a never-active relationship that ended) is INFO in every mode: a cancelled row with no
-- activated_by is indistinguishable from a pre-193 ended relationship (see the 231 header).
--
-- On 000-219 the D1/D2/D3/D4 rows FAIL: that is the reproduction. On 000-231 every row PASSes.
-- Output: `PASS|id|detail`, `FAIL|id|detail`, `INFO|M|table|op|state|result`.

\set ON_ERROR_STOP off
\if :{?od42}
\else
\set od42 candidate
\endif
begin;
create temp table res(id text, ok boolean, detail text);
create temp table mx(tbl text, op text, st text, r text);
create temp table cfg(k text primary key, v text);
insert into cfg values ('od42', :'od42');
grant all on res, mx, cfg to authenticated;
grant select, insert, update, delete on storage.objects to authenticated;

-- Run `stmt` as `u` (RLS on) and KEEP its effect. 'ok/n=<rows>' or '<SQLSTATE>:<message>'.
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

-- Run `stmt` as `u` and UNDO it (subtransaction rolled back). Same result shape.
create function pg_temp.probe(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin
    execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
    raise exception using errcode = 'P0001', message = '__probe_undo__';
  exception when others then
    if sqlerrm <> '__probe_undo__' then r := sqlstate || ':' || left(sqlerrm, 70); end if;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

-- `q` (a SELECT returning one integer) as `u`: the integer, or -1 on error (the error is refused).
create function pg_temp.cnt(u uuid, q text) returns int language plpgsql as $$
declare n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute q into n; exception when others then n := -1; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return coalesce(n, 0);
end $$;

-- A write result means "it changed something" only when ok/n>0.
create function pg_temp.wrote(r text) returns boolean language sql immutable as
$$ select r like 'ok/n=%' and r <> 'ok/n=0' $$;

-- Fixtures (as postgres: the service path) ----------------------------------------------------
create temp table pairs(st text primary key, k uuid, c uuid, pr uuid, ws uuid, cs uuid, cd uuid);
insert into pairs(st, k, c, pr, ws, cs, cd)
select s, md5('p5rel-k-'||s)::uuid, md5('p5rel-c-'||s)::uuid, md5('p5rel-p-'||s)::uuid,
       md5('p5rel-w-'||s)::uuid, md5('p5rel-cs-'||s)::uuid, md5('p5rel-cd-'||s)::uuid
  from unnest(array['A','S','E','W','P','Q','R','N']) s;
-- extra actors: TL team lead of K_A; V vendor hosting an event C_A registered for; M a member
create temp table who(n text primary key, id uuid);
insert into who values ('TL', md5('p5rel-tl')::uuid), ('V', md5('p5rel-v')::uuid),
                       ('M', md5('p5rel-m')::uuid), ('EV', md5('p5rel-ev')::uuid);
grant select on pairs, who to authenticated;

insert into auth.users(id, email)
select k, 'p5rel-k-'||lower(st)||'@local' from pairs
union all select c, 'p5rel-c-'||lower(st)||'@local' from pairs
union all select id, 'p5rel-'||lower(n)||'@local' from who where n <> 'EV'
on conflict (id) do nothing;
update public.user_profiles set role = 'coach'  where id in (select k from pairs) or id = (select id from who where n='TL');
update public.user_profiles set role = 'vendor' where id = (select id from who where n='V');
-- Shape-adaptive: under B5-R option B/C (coach eligibility) the coaches are approved first, so the
-- same rows run on the candidate and on the option branch. (No-op on the candidate.)
do $e$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $u$update public.coach_eligibility set status = 'approved'
              where coach_id in (select k from pairs) or coach_id = (select id from who where n='TL')$u$;
end if; end $e$;
update public.user_profiles set first_name = 'Client', parq_answers = '{"q1":false}'::jsonb,
       medical_conditions = 'asthma' where id in (select c from pairs);

-- relationships in each state (service path, then the parties' own moves where they have one)
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
select k, c, case st when 'Q' then 'pending' when 'P' then 'pending' when 'W' then 'pending'
                     when 'R' then 'pending' else 'active' end,
       case st when 'Q' then 'coach' else 'client' end
  from pairs where st <> 'N';
update public.coach_client_relationships set status = 'suspended'
 where coach_id = (select k from pairs where st='S');
select pg_temp.run_as(c, format($s$update public.coach_client_relationships set status='cancelled'
  where coach_id=%L and client_id=%L$s$, k, c)) from pairs where st in ('E','W');
select pg_temp.run_as(k, format($s$update public.coach_client_relationships set status='rejected'
  where coach_id=%L and client_id=%L$s$, k, c)) from pairs where st = 'R';
insert into res
select 'F00 fixture: '||p.st, coalesce(r.status, 'none') =
         case p.st when 'A' then 'active' when 'S' then 'suspended' when 'E' then 'cancelled'
                   when 'W' then 'cancelled' when 'P' then 'pending' when 'Q' then 'pending'
                   when 'R' then 'rejected' else 'none' end
         and (p.st <> 'E' or r.activated_by is not null) and (p.st <> 'W' or r.activated_by is null),
       coalesce(r.status, 'none')||' activated_by='||coalesce(r.activated_by, 'null')
  from pairs p left join public.coach_client_relationships r on r.coach_id = p.k and r.client_id = p.c;

insert into public.coach_team_members(coach_id, member_id, role, status)
select (select id from who where n='TL'), k, 'coach', 'active' from pairs where st = 'A';
insert into public.events(id, title, event_date, vendor_id, status)
values ((select id from who where n='EV'), 'p5rel event', now() + interval '7 days', (select id from who where n='V'), 'published');
insert into public.event_registrations(event_id, user_id, status)
select (select id from who where n='EV'), c, 'registered' from pairs where st = 'A';

-- the client's data, every row keyed to its own coach where the table has a coach column
insert into public.workout_programs(id, coach_id, name) select pr, k, 'p5rel program '||st from pairs;
insert into public.workout_program_assignments(program_id, client_id, coach_id, status)
select pr, c, k, 'active' from pairs;
insert into public.workout_sessions(id, user_id, workout_title, status, started_at, completed_at)
select ws, c, 'Session', 'completed', now() - interval '1 hour', now() from pairs;
insert into public.workout_set_logs(session_id, user_id, exercise_name, set_number, reps, set_id)
select ws, c, 'Squat', 1, 5, 'set-1' from pairs;
insert into public.workout_feedback(session_id, user_id, coach_id, rating, notes)
select ws, c, k, 4, 'knee hurts' from pairs;
insert into public.weekly_feedback(program_id, subject_id, week, recovery, pain, client_note)
select pr, c, 1, 5, '["knee"]'::jsonb, 'tired' from pairs;
insert into public.predictions(subject_id, program_id, prediction) select c, pr, '{"x":1}'::jsonb from pairs;
insert into public.communications(id, subject_id, coach_id, program_id, type, brief, status)
select cs, c, k, pr, 'weekly_review', '{"client_name":"Client"}'::jsonb, 'sent' from pairs
union all
select cd, c, k, pr, 'weekly_review', '{"client_name":"Client"}'::jsonb, 'draft' from pairs;
insert into public.goals(client_id, coach_id, title, status) select c, k, 'Lose 5kg', 'active' from pairs;
insert into public.action_items(client_id, coach_id, title, created_by, status)
select c, k, 'Walk', 'coach', 'pending' from pairs;
insert into public.client_habits(client_id, coach_id, name) select c, k, 'Water' from pairs;
insert into public.client_nutrition_plans(client_id, coach_id, calories_target) select c, k, 2000 from pairs;
insert into public.client_schedules(client_id, coach_id, days, session_time) select c, k, '{mon}', '07:00' from pairs;
insert into public.client_session_credits(client_id, coach_id, sessions_total) select c, k, 4 from pairs;
insert into public.payments(user_id, kind, coach_id, amount_cents, status) select c, 'package', k, 1000, 'paid' from pairs;
insert into public.subscriptions(user_id, kind, coach_id, status) select c, 'coach', k, 'active' from pairs;
insert into public.coach_video_responses(coach_id, client_id, notes) select k, c, 'form check' from pairs;
insert into public.coaching_calls(coach_id, client_id, scheduled_at, status)
select k, c, now() + interval '1 day', 'scheduled' from pairs;
insert into public.coach_notes(coach_id, client_id, body) select k, c, 'note' from pairs;
insert into public.assessment_access_log(coach_id, client_id, event) select k, c, 'assessment_view' from pairs;
insert into public.body_measurements(user_id, waist_cm) select c, 80 from pairs;
-- Phase 5 integration: 238 requires total_score = the sum of its components (NOT VALID: new rows only).
insert into public.daily_scores(user_id, score_date, workout_points, nutrition_points, total_score) select c, current_date, 30, 20, 50 from pairs;
insert into public.habit_logs(user_id, logged_date, completed) select c, current_date, true from pairs;
insert into public.nutrition_logs(user_id, food_name, calories) select c, 'Oats', 300 from pairs;
insert into public.progress_photo_logs(user_id, storage_path) select c, c::text||'/front.jpg' from pairs;
insert into public.score_events(user_id, category, action, points) select c, 'workout', 'complete', 10 from pairs;
insert into public.user_scores(user_id, lifetime_score) select c, 10 from pairs on conflict (user_id) do nothing;
insert into public.weekly_checkins(user_id, week_number, week_start_date, coach_id, weight_kg)
select c, 1, current_date, k, 80 from pairs;
insert into public.weight_logs(user_id, weight_kg) select c, 80 from pairs;
insert into public.decision_traces(subject_id, context, result, trace) select c, '{}'::jsonb, '{}'::jsonb, '[]'::jsonb from pairs;
insert into public.audit_identity_map(pseudonym, subject_id) select md5('p5rel-ps-'||st)::uuid, c from pairs
on conflict do nothing;
insert into public.audit_events(subject_pseudonym, action, outcome, actor_provenance, category)
select m.pseudonym, 'checkin.read', 'success', 'system', 'phi_read'
  from pairs p join public.audit_identity_map m on m.subject_id = p.c;
insert into public.audit_incidents(summary, occurred_at, severity, actor_identity, actor_provenance)
select 'x', now(), 'Informational', c, 'system' from pairs;
insert into storage.buckets(id, name) values ('progress-photos', 'progress-photos') on conflict do nothing;
insert into storage.objects(bucket_id, name, owner) select 'progress-photos', c::text||'/front.jpg', c from pairs;
insert into public.conversations(participant_1, participant_2) select k, c from pairs;
insert into public.messages(conversation_id, sender_id, content)
select v.id, p.c, 'hi coach' from pairs p join public.conversations v on v.participant_2 = p.c;

-- The surface: every relation through which a coach reaches a client's rows.
--   gate   a policy gated on is_active_coach_of (or an explicit status='active')
--   keyed  a coach arm keyed on the row's coach column (or program authorship) -- OD-42 class
--   money  financial records (payments to the coach): kept readable for accounting (OD-42 default)
--   own    the coach's own record (its notes, its own access log)
--   chat   conversation participants (messaging policy, not relationship-gated)
create temp table surf(tbl text primary key, subj text, kind text, sel text);
insert into surf values
 ('body_measurements','user_id','gate',null), ('daily_scores','user_id','gate',null),
 ('habit_logs','user_id','gate',null), ('nutrition_logs','user_id','gate',null),
 ('progress_photo_logs','user_id','gate',null), ('score_events','user_id','gate',null),
 ('user_scores','user_id','gate',null), ('weekly_checkins','user_id','gate',null),
 ('weight_logs','user_id','gate',null), ('workout_sessions','user_id','gate',null),
 ('workout_set_logs','user_id','gate',null), ('decision_traces','subject_id','gate',null),
 ('audit_incidents','actor_identity','gate',null), ('user_profiles','id','gate',null),
 ('storage.objects','owner','gate','bucket_id = ''progress-photos'' and owner'),
 ('coach_client_workout_stats','client_id','gate',null),
 ('action_items','client_id','keyed',null), ('client_habits','client_id','keyed',null),
 ('client_nutrition_plans','client_id','keyed',null), ('client_schedules','client_id','keyed',null),
 ('coach_video_responses','client_id','keyed',null), ('coaching_calls','client_id','keyed',null),
 ('communications','subject_id','keyed',null), ('goals','client_id','keyed',null),
 ('workout_feedback','user_id','keyed',null), ('workout_program_assignments','client_id','keyed',null),
 ('weekly_feedback','subject_id','keyed',null), ('predictions','subject_id','keyed',null),
 ('payments','user_id','money',null), ('subscriptions','user_id','money',null),
 ('client_session_credits','client_id','money',null),
 ('coach_notes','client_id','own',null), ('assessment_access_log','client_id','own',null),
 ('conversations','participant_2','chat',null), ('messages','sender_id','chat',null);
grant select on surf to authenticated;

create function pg_temp.rel(t text) returns text language sql immutable as
$$ select case when t like '%.%' then t else 'public.'||t end $$;

-- READ matrix: rows of C_s visible to K_s ------------------------------------------------------
insert into mx
select s.tbl, 'read', p.st,
       pg_temp.cnt(p.k, format('select count(*) from %s where %s = %L', pg_temp.rel(s.tbl),
                               coalesce(s.sel, s.subj), p.c))::text
  from surf s cross join pairs p;
-- extra actors against C_A
insert into mx
select s.tbl, 'read', w.n,
       pg_temp.cnt(w.id, format('select count(*) from %s where %s = %L', pg_temp.rel(s.tbl),
                                coalesce(s.sel, s.subj), (select c from pairs where st='A')))::text
  from surf s cross join who w where w.n <> 'EV';

-- WRITE matrix: update (no-op) and delete, each undone --------------------------------------
insert into mx
select s.tbl, 'update', p.st,
       pg_temp.probe(p.k, format('update %s set %I = %I where %s = %L', pg_temp.rel(s.tbl), s.subj, s.subj,
                                 coalesce(s.sel, s.subj), p.c))
  from surf s cross join pairs p where s.tbl not in ('coach_client_workout_stats');
insert into mx
select s.tbl, 'delete', p.st,
       pg_temp.probe(p.k, format('delete from %s where %s = %L', pg_temp.rel(s.tbl), coalesce(s.sel, s.subj), p.c))
  from surf s cross join pairs p where s.tbl not in ('coach_client_workout_stats', 'user_profiles');
insert into mx
select s.tbl, op, w.n,
       pg_temp.probe(w.id, case op
         when 'update' then format('update %s set %I = %I where %s = %L', pg_temp.rel(s.tbl), s.subj, s.subj,
                                   coalesce(s.sel, s.subj), (select c from pairs where st='A'))
         else format('delete from %s where %s = %L', pg_temp.rel(s.tbl), coalesce(s.sel, s.subj),
                     (select c from pairs where st='A')) end)
  from surf s cross join who w cross join unnest(array['update','delete']) op
 where w.n <> 'EV' and s.tbl not in ('coach_client_workout_stats', 'user_profiles');

-- App-shaped coach writes (each undone): the coach's own screens' payloads
insert into mx
select x.tbl, 'insert', p.st, pg_temp.probe(p.k, format(x.stmt, p.c, p.k, p.pr, p.ws))
  from pairs p cross join (values
   ('action_items',        $q$insert into public.action_items(client_id, coach_id, title, created_by, status) values (%L, %L, 'x', 'coach', 'pending') $q$),
   ('client_habits',       $q$insert into public.client_habits(client_id, coach_id, name) values (%L, %L, 'x') $q$),
   ('client_nutrition_plans', $q$insert into public.client_nutrition_plans(client_id, coach_id, calories_target, is_active) values (%L, %L, 1, false) $q$),
   ('coach_video_responses',  $q$insert into public.coach_video_responses(client_id, coach_id, notes) values (%L, %L, 'x') $q$),
   ('coaching_calls',      $q$insert into public.coaching_calls(client_id, coach_id, scheduled_at, status) values (%L, %L, now() + interval '2 days', 'scheduled') $q$),
   ('weekly_feedback',     $q$insert into public.weekly_feedback(subject_id, program_id, week, coach_note) select %1$L, %3$L, 2, 'x' $q$),
   ('workout_program_assignments', $q$insert into public.workout_program_assignments(client_id, coach_id, program_id, status) values (%L, %L, %L, 'active') $q$),
   ('goals',               $q$insert into public.goals(client_id, coach_id, title) values (%L, %L, 'x') $q$)
  ) x(tbl, stmt);
-- weekly_feedback through the app's own upsert shape (coach_program_service.dart:110), subject resolved by the trigger
insert into mx
select 'weekly_feedback', 'upsert', p.st,
       pg_temp.probe(p.k, format($q$insert into public.weekly_feedback(program_id, week, coach_note) values (%L, 1, 'x')
                                    on conflict (program_id, week) do update set coach_note = excluded.coach_note$q$, p.pr))
  from pairs p;
-- column writes a coach screen makes
insert into mx
select x.tbl, x.op, p.st, pg_temp.probe(p.k, format(x.stmt, p.c, p.k))
  from pairs p cross join (values
   ('goals', 'update-progress', $q$update public.goals set current_value = 1 where client_id = %L and coach_id = %L$q$),
   ('weekly_feedback', 'update-note', $q$update public.weekly_feedback set coach_note = 'x' where subject_id = %L and program_id in (select id from public.workout_programs where coach_id = %L)$q$),
   ('weekly_checkins', 'review', $q$update public.weekly_checkins set feedback_message = 'x' where user_id = %L and %L is not null$q$),
   ('user_profiles', 'update-name', $q$update public.user_profiles set first_name = 'x' where id = %L and %L is not null$q$),
   ('user_profiles', 'update-coaching-mode', $q$update public.user_profiles set coaching_mode = coaching_mode where id = %L and %L is not null$q$)
  ) x(tbl, op, stmt);

-- Definer functions and RPCs (each undone)
insert into mx
select x.f, 'rpc', p.st, pg_temp.probe(p.k, format(x.stmt, p.c, p.pr, p.cd))
  from pairs p cross join (values
   ('get_client_assessment',  $q$select * from public.get_client_assessment(%L)$q$),
   ('audit_read_events',      $q$select * from public.audit_read_events(%L, 10)$q$),
   ('coach_client_ai_signals', $q$select * from public.coach_client_ai_signals() s where s.client_id = %L$q$),
   ('assemble_weekly_review', $q$select 1 from public.assemble_weekly_review(%L, %L, 1) b where b->>'status' = 'ok'$q$),
   ('create_weekly_review',   $q$select 1 from public.create_weekly_review(%L, %L, 1) b where b->>'status' = 'ok'$q$),
   ('update_communication',   $q$select public.update_communication(%3$L, 'client text', 'coach text')$q$),
   ('send_communication',     $q$select public.send_communication(%3$L)$q$)
  ) x(f, stmt);

-- Assertions --------------------------------------------------------------------------------
-- D1: a coach that never coached the client reads none of its non-financial rows
insert into res
select 'D1 '||m.tbl||' read by '||m.st, m.r::int = 0, 'rows='||m.r
  from mx m join surf s on s.tbl = m.tbl
 where m.op = 'read' and m.st in ('P','Q','R','N') and s.kind in ('gate','keyed');
-- D1b: the same for the definer read functions (ok/n=0 or refused)
insert into res
select 'D1b '||m.tbl||' by '||m.st, not pg_temp.wrote(m.r), m.r
  from mx m where m.op = 'rpc' and m.st in ('P','Q','R','N')
   and m.tbl in ('get_client_assessment','audit_read_events','coach_client_ai_signals','assemble_weekly_review');
-- D2: a coach that is not the ACTIVE coach writes nothing of the client's
insert into res
select 'D2 '||m.tbl||' '||m.op||' by '||m.st, not pg_temp.wrote(m.r), m.r
  from mx m
 where m.st in ('S','E','W','P','Q','R','N')
   and (m.op in ('update','delete','insert','upsert','update-progress','update-note','review','update-name')
        or m.op = 'update-coaching-mode'
        or (m.op = 'rpc' and m.tbl in ('create_weekly_review','update_communication','send_communication')))
   and m.tbl not in ('coach_notes', 'conversations', 'messages');  -- own notes, own chat: see INFO
-- D2b: suspended and ended coaches read nothing through the active-coach gate (all OD-42 variants)
insert into res
select 'D2b '||m.tbl||' read by '||m.st, m.r::int = 0, 'rows='||m.r
  from mx m join surf s on s.tbl = m.tbl where m.op = 'read' and m.st in ('S','E','W') and s.kind = 'gate';
insert into res
select 'D2c '||m.tbl||' by '||m.st, not pg_temp.wrote(m.r), m.r
  from mx m where m.op = 'rpc' and m.st in ('S','E','W')
   and m.tbl in ('get_client_assessment','audit_read_events','coach_client_ai_signals','assemble_weekly_review');
-- D5: team lead, vendor, another member: nothing of C_A's coaching data, no writes
insert into res
select 'D5 '||m.tbl||' read by '||m.st, m.r::int = 0, 'rows='||m.r
  from mx m join surf s on s.tbl = m.tbl
 where m.op = 'read' and m.st in ('TL','V','M') and s.kind in ('gate','keyed','money','own','chat');
insert into res
select 'D5w '||m.tbl||' '||m.op||' by '||m.st, not pg_temp.wrote(m.r), m.r
  from mx m where m.op in ('update','delete') and m.st in ('TL','V','M');
-- Positive controls: the active coach still reads and writes what its screens need
insert into res
select 'POS '||m.tbl||' read by A', m.r::int > 0, 'rows='||m.r
  from mx m join surf s on s.tbl = m.tbl where m.op = 'read' and m.st = 'A' and s.kind in ('gate','keyed','money','own','chat');
insert into res
select 'POS '||m.tbl||' '||m.op||' by A', pg_temp.wrote(m.r), m.r
  from mx m where m.st = 'A' and (m.tbl, m.op) in (
    ('action_items','insert'), ('client_habits','insert'), ('client_nutrition_plans','insert'),
    ('coach_video_responses','insert'), ('coaching_calls','insert'), ('weekly_feedback','insert'),
    ('weekly_feedback','upsert'), ('weekly_feedback','update-note'), ('goals','update-progress'),
    ('weekly_checkins','review'), ('workout_program_assignments','insert'),
    ('get_client_assessment','rpc'), ('audit_read_events','rpc'), ('coach_client_ai_signals','rpc'),
    ('assemble_weekly_review','rpc'), ('create_weekly_review','rpc'),
    ('update_communication','rpc'), ('send_communication','rpc'));
-- The client still manages its own rows (positive controls for the goal and feedback guards)
insert into res select 'POS goals: the client updates its own goal', pg_temp.wrote(r), r
  from (select pg_temp.probe(c, format($q$update public.goals set current_value = 2 where client_id = %L$q$, c)) r
          from pairs where st = 'A') t;
insert into res select 'POS goals: the client hands its goal to a coach of its choice', pg_temp.wrote(r), r
  from (select pg_temp.probe(c, format($q$update public.goals set coach_id = %L where client_id = %L$q$,
                                       (select k from pairs where st='N'), c)) r from pairs where st = 'A') t;
insert into res select 'POS weekly_feedback: the subject writes its own feedback', pg_temp.wrote(r), r
  from (select pg_temp.probe(c, format($q$insert into public.weekly_feedback(subject_id, program_id, week, client_note) values (%L, %L, 3, 'x')$q$, c, pr)) r
          from pairs where st = 'N') t;

-- D3: goals cannot be re-homed into another account
--   G01 a member (no coach at all) creates its own goal naming itself as coach, then moves it to the victim
select pg_temp.run_as((select id from who where n='M'),
  format($q$insert into public.goals(client_id, coach_id, title) values (%L, %L, 'planted')$q$,
         (select id from who where n='M'), (select id from who where n='M')));
insert into res
select 'G01 a member cannot move its own goal into another account', not pg_temp.wrote(r)
       and (select count(*) from public.goals where title = 'planted' and client_id = (select c from pairs where st='A')) = 0, r
  from (select pg_temp.run_as((select id from who where n='M'),
          format($q$update public.goals set client_id = %L where title = 'planted'$q$, (select c from pairs where st='A'))) r) t;
--   G02 the active coach cannot move its client's goal to another account
insert into res
select 'G02 the active coach cannot move a client goal to another account', not pg_temp.wrote(r), r
  from (select pg_temp.probe(k, format($q$update public.goals set client_id = %L where client_id = %L$q$,
                                       (select c from pairs where st='N'), c)) r from pairs where st='A') t;
--   G04 a coach active for TWO clients cannot move one client's goal into the other's account
insert into auth.users(id, email) values (md5('p5rel-c-A2')::uuid, 'p5rel-c-a2@local') on conflict (id) do nothing;
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
values ((select k from pairs where st='A'), md5('p5rel-c-A2')::uuid, 'active', 'client');
insert into res
select 'G04 a coach cannot move a goal between two of its active clients', not pg_temp.wrote(r)
       and (select count(*) from public.goals where client_id = md5('p5rel-c-A2')::uuid) = 0, r
  from (select pg_temp.probe(k, format($q$update public.goals set client_id = %L where client_id = %L$q$,
                                       md5('p5rel-c-A2')::uuid, c)) r from pairs where st='A') t;
--   G03 the active coach cannot hand its client's goal to another coach
insert into res
select 'G03 the active coach cannot re-key a client goal to another coach', not pg_temp.wrote(r), r
  from (select pg_temp.probe(k, format($q$update public.goals set coach_id = %L where client_id = %L$q$,
                                       (select k from pairs where st='N'), c)) r from pairs where st='A') t;

-- PR (232): the active coach cannot rewrite what the client declares about itself
insert into res
select 'PR0'||x.n||' the active coach cannot rewrite the client''s '||x.what, not pg_temp.wrote(r), r
  from pairs p cross join lateral (values
    (1, 'PAR-Q answers',        $q$update public.user_profiles set parq_answers = '{"forged":true}' where id = %L$q$),
    (2, 'medical conditions',   $q$update public.user_profiles set medical_conditions = 'none', has_injuries = false where id = %L$q$),
    (3, 'consent',              $q$update public.user_profiles set consent_agreed = true, consent_date = now() where id = %L$q$),
    (4, 'name and phone',       $q$update public.user_profiles set first_name = 'x', phone = '1' where id = %L$q$)
  ) x(n, what, stmt)
  cross join lateral (select pg_temp.probe(p.k, format(x.stmt, p.c)) r) t
 where p.st = 'A';
insert into res
select 'PR05 the client still edits its own intake and name (positive control)', pg_temp.wrote(r), r
  from (select pg_temp.probe(c, format($q$update public.user_profiles set parq_answers = '{"q1":true}', first_name = 'Me' where id = %L$q$, c)) r
          from pairs where st = 'A') t;
-- PR06 (integration review IR-3): the Admin layer's rename path keeps working. admin_update_user_name is
--   authorized by admin_can('Users','update') -- held by the `support` admin role (155) -- not by
--   user_profiles.role = 'admin'. A support staffer whose profile role is NOT admin renames a client.
insert into auth.users(id, email) values (md5('p5rel-support')::uuid, 'p5rel-support@local') on conflict (id) do nothing;
insert into public.admin_role_assignments(user_id, admin_role, granted_by)
values (md5('p5rel-support')::uuid, 'support', md5('p5rel-support')::uuid) on conflict do nothing;
insert into res
select 'PR06 a support staffer (Admin layer, profile role not admin) still renames a user (admin_update_user_name)',
       r like 'ok/%' and not exists (select 1 from public.user_profiles where id = md5('p5rel-support')::uuid and role = 'admin'), r
  from (select pg_temp.probe(md5('p5rel-support')::uuid,
          format($q$select public.admin_update_user_name(%L, 'Renamed', 'BySupport')$q$, c)) r
          from pairs where st = 'A') t;
-- PR07: the same allowance does not reach the client's other declarations: a coach who ALSO holds the
--   support role still cannot rewrite its client's PAR-Q answers directly.
insert into public.admin_role_assignments(user_id, admin_role, granted_by)
select k, 'support', k from pairs where st = 'A' on conflict do nothing;
insert into res
select 'PR07 a coach holding the support role still cannot rewrite its client''s PAR-Q answers', not pg_temp.wrote(r), r
  from (select pg_temp.probe(k, format($q$update public.user_profiles set parq_answers = '{"forged":true}' where id = %L$q$, c)) r
          from pairs where st = 'A') t;
delete from public.admin_role_assignments where user_id = (select k from pairs where st = 'A') and admin_role = 'support';

-- D4: a weekly review is never addressed to a coach who is not entitled to the subject
--   C_A's old program (authored by K_E, its former coach: K_E coached C_A, C_A ended it) still
--   has a feedback row for C_A
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
values ((select k from pairs where st='E'), (select c from pairs where st='A'), 'active', 'client');
select pg_temp.run_as(c, format($s$update public.coach_client_relationships set status='cancelled'
  where coach_id=%L and client_id=%L$s$, (select k from pairs where st='E'), c)) from pairs where st = 'A';
insert into public.workout_programs(id, coach_id, name)
values (md5('p5rel-oldprog')::uuid, (select k from pairs where st='E'), 'old program of C_A');
insert into public.weekly_feedback(program_id, subject_id, week, recovery)
values (md5('p5rel-oldprog')::uuid, (select c from pairs where st='A'), 1, 4);
select pg_temp.run_as(k, format($q$select public.create_weekly_review(%L, %L, 1)$q$, c, md5('p5rel-oldprog')::uuid))
  from pairs where st = 'A';
insert into res
select 'CR01 a review on a former coach''s program is not addressed to that former coach',
       (select count(*) from public.communications
         where subject_id = (select c from pairs where st='A') and program_id = md5('p5rel-oldprog')::uuid
           and coach_id = (select k from pairs where st='E')) = 0,
       'rows addressed to K_E='||(select count(*) from public.communications
         where subject_id = (select c from pairs where st='A') and program_id = md5('p5rel-oldprog')::uuid
           and coach_id = (select k from pairs where st='E'));
insert into res
select 'CR02 the former coach reads no review of C_A built after the end',
       pg_temp.cnt(k, format($q$select count(*) from public.communications where subject_id = %L and program_id = %L$q$,
                             (select c from pairs where st='A'), md5('p5rel-oldprog')::uuid)) = 0, 'K_E'
  from pairs where st = 'E';
insert into res
select 'CR03 the active coach that built it owns it (positive control)',
       pg_temp.cnt(k, format($q$select count(*) from public.communications where subject_id = %L and program_id = %L$q$,
                             c, md5('p5rel-oldprog')::uuid)) = 1, 'K_A'
  from pairs where st = 'A';
-- WF01 the author of a program not assigned to C_A writes no feedback about C_A
insert into res
select 'WF01 a program author cannot write weekly feedback about a client it does not coach',
       not pg_temp.wrote(r), r
  from (select pg_temp.probe((select k from pairs where st='N'),
          format($q$insert into public.weekly_feedback(subject_id, program_id, week, coach_note) values (%L, %L, 9, 'x')$q$,
                 (select c from pairs where st='A'), (select pr from pairs where st='N'))) r) t;

-- OD-42 (owner): ended and suspended coaches' reads of rows keyed to them
insert into res
select 'OD42-'||(select v from cfg where k='od42')||' '||m.tbl||' read by '||m.st,
       case (select v from cfg where k='od42')
         when 'none' then m.r::int = 0
         when 'v3'   then (m.st = 'S') = (m.r::int > 0)
         else m.r::int > 0 end,
       'rows='||m.r
  from mx m join surf s on s.tbl = m.tbl
 where m.op = 'read' and m.st in ('S','E') and s.kind = 'keyed'
   and (select v from cfg where k='od42') in ('none','history','v3');

-- PX1 (Phase 6 WP2, integrated mutant A02 survived): a PENDING coach must read none of its own rows about
-- a client even when that client has ANOTHER, active coach -- has_coached() is about THIS coach.
insert into public.coach_client_relationships(coach_id, client_id, status, initiated_by)
values ((select k from pairs where st='A'), (select c from pairs where st='P'), 'active', 'client')
on conflict do nothing;
insert into res
select 'PX1 a pending coach reads none of its own '||v.t||' rows about a client who has ANOTHER active coach', x.n = 0, 'rows='||x.n
  from (values ('goals'), ('client_schedules'), ('client_habits')) v(t)
  cross join lateral (select pg_temp.cnt((select k from pairs where st='P'),
          format('select count(*)::int from public.%I where client_id = %L', v.t, (select c from pairs where st='P'))) n) x;

-- Output -----------------------------------------------------------------------------------
select 'INFO|M|'||m.tbl||'|'||m.op||'|'||m.st||'|'||m.r from mx m order by m.tbl, m.op, m.st;
select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || coalesce(detail, '')
  from res order by id;
rollback;
