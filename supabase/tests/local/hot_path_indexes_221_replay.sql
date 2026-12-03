-- Migration 221 regression (architecture review R3-7 / R3-19: hot-path FK indexes).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
-- Seeds a SMALL synthetic volume inside the transaction (300 users, 270 conversations x 100
-- messages, 5,400 sessions x 12 set logs, 1,350 calls, 2,700 slots -- about 0.1 M rows, rolled back),
-- ANALYZEs, and EXPLAINs the app's own hot queries as the signed-in user (RLS on). Each I-row
-- asserts the PLAN SHAPE (no Seq Scan on the hot table; the 221 index is used), never a timing.
-- On 000-220 the I-rows FAIL (Seq Scan: the reproduction); on 000-221 every row PASSes.
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

-- EXPLAIN `q` as user `u` (role authenticated, RLS on); the plan as one line.
create function pg_temp.plan_as(u uuid, q text) returns text language plpgsql as $$
declare l text; p text := '';
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin
    for l in execute 'explain (costs off) ' || q loop p := p || ' / ' || btrim(l); end loop;
  exception when others then p := 'ERROR ' || sqlstate || ':' || left(sqlerrm, 80); end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return p;
end $$;

-- Seed (postgres, triggers off for speed: this is volume, not behaviour) -----------------------
set local session_replication_role = replica;
insert into auth.users(id,email)
  select ('12210000-0000-0000-0000-'||lpad(g::text,12,'0'))::uuid, 'ix'||g||'@local' from generate_series(1,300) g;
insert into public.user_profiles(id,email,role,first_name,last_name)
  select id, email, case when right(id::text,1)='0' then 'coach' else 'client' end, 'I', 'X'
    from auth.users where email like 'ix%@local';
-- client g -> coach ((g/10)*10+10)
insert into public.coach_client_relationships(coach_id,client_id,status)
  select ('12210000-0000-0000-0000-'||lpad(((g/10)*10+10)::text,12,'0'))::uuid,
         ('12210000-0000-0000-0000-'||lpad(g::text,12,'0'))::uuid, 'active'
    from generate_series(1,299) g where g % 10 <> 0;
insert into public.conversations(id,participant_1,participant_2,last_message_at)
  select gen_random_uuid(), coach_id, client_id, now() from public.coach_client_relationships
   where client_id::text like '12210000-%';
insert into public.messages(conversation_id,sender_id,content,sent_at,is_read)
  select c.id, case when g % 2 = 0 then c.participant_1 else c.participant_2 end, 'm'||g,
         now() - make_interval(mins => g), g > 3
    from public.conversations c, generate_series(1,100) g where c.participant_2::text like '12210000-%';
insert into public.workout_sessions(id,user_id,workout_title,status,started_at,completed_at)
  select gen_random_uuid(), r.client_id, 'W'||g, 'completed', now() - make_interval(days => g), now() - make_interval(days => g)
    from public.coach_client_relationships r, generate_series(1,20) g where r.client_id::text like '12210000-%';
insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,completed)
  select s.id, s.user_id, 'Ex'||(g % 6), g, 8, 50, true
    from public.workout_sessions s, generate_series(1,12) g where s.user_id::text like '12210000-%';
insert into public.coaching_calls(coach_id,client_id,scheduled_at,status)
  select r.coach_id, r.client_id, now() + make_interval(days => g), 'scheduled'
    from public.coach_client_relationships r, generate_series(1,5) g where r.client_id::text like '12210000-%';
insert into public.coach_availability(coach_id,slot_time,duration_minutes,is_booked)
  select ('12210000-0000-0000-0000-'||lpad((c*10)::text,12,'0'))::uuid, now() + make_interval(hours => g), 30, false
    from generate_series(1,30) c, generate_series(1,90) g;
set local session_replication_role = origin;
analyze public.messages; analyze public.conversations; analyze public.workout_set_logs;
analyze public.coaching_calls; analyze public.coach_availability; analyze public.workout_sessions;

do $$
declare
  U  constant uuid := '12210000-0000-0000-0000-000000000001';   -- a client
  K  constant uuid := '12210000-0000-0000-0000-000000000010';   -- U's coach
  cv uuid; p text;
begin
  select id into cv from public.conversations where participant_2 = U;

  -- I01 messaging_service.dart: the chat page (conversation_id eq, order sent_at desc, limit 50)
  p := pg_temp.plan_as(U, format('select * from public.messages where conversation_id = %L order by sent_at desc limit 50', cv));
  insert into res values ('I01 the chat page reads messages by index, not a Seq Scan (R3-7)',
    p !~ 'Seq Scan on messages' and p ~ 'messages_conversation_sent_221', p);

  -- I02 messaging_service.dart:327: the unread count
  p := pg_temp.plan_as(U, format('select id from public.messages where is_read = false and sender_id <> %L and conversation_id in (%L)', U, cv));
  insert into res values ('I02 the unread count reads messages by index, not a Seq Scan (R3-7)',
    p !~ 'Seq Scan on messages' and p ~ 'messages_conversation_sent_221', p);

  -- I03 messaging_service.dart: the inbox (participant_1 or participant_2, order by last_message_at)
  p := pg_temp.plan_as(U, format('select id, last_message_at from public.conversations where participant_1 = %L or participant_2 = %L order by last_message_at desc', U, U));
  insert into res values ('I03 the inbox reads conversations by index, not a Seq Scan (R3-7)',
    p !~ 'Seq Scan on conversations' and p ~ 'conversations_participant_[12]_221', p);

  -- I04 shares_conversation_with() (the conversation_participant_profiles view, R3-19), per profile
  p := pg_temp.plan_as(U, format('select 1 from public.conversations c where (c.participant_1 = %L and c.participant_2 = %L) or (c.participant_2 = %L and c.participant_1 = %L)', U, K, U, K));
  insert into res values ('I04 the participant-profile probe reads conversations by index (R3-19)',
    p !~ 'Seq Scan on conversations' and p ~ 'conversations_participant_[12]_221', p);

  -- I05 workout_service.dart:339: the PR lookup (user_id, completed, exercise_name)
  p := pg_temp.plan_as(U, format('select weight_kg, reps from public.workout_set_logs where user_id = %L and completed = true and exercise_name = %L', U, 'Ex1'));
  insert into res values ('I05 the PR lookup reads set logs by index, not a Seq Scan (R3-7)',
    p !~ 'Seq Scan on workout_set_logs' and p ~ 'workout_set_logs_user_exercise_221', p);

  -- I06 workout_service.dart:378: the exercise-name history (user_id, completed)
  p := pg_temp.plan_as(U, format('select exercise_name from public.workout_set_logs where user_id = %L and completed order by id limit 1000', U));
  insert into res values ('I06 the exercise-name history reads set logs by index (R3-7)',
    p !~ 'Seq Scan on workout_set_logs' and p ~ 'workout_set_logs_user_exercise_221', p);

  -- I07 the coach reading a client's set logs (RLS via is_active_coach_of)
  p := pg_temp.plan_as(K, format('select weight_kg, reps from public.workout_set_logs where user_id = %L and completed', U));
  insert into res values ('I07 a coach reads a client''s set logs by index (R3-7)',
    p !~ 'Seq Scan on workout_set_logs' and p ~ 'workout_set_logs_user_exercise_221', p);

  -- I08 coach_availability_screen.dart / booking: the coach's upcoming calls
  p := pg_temp.plan_as(K, format('select * from public.coaching_calls where coach_id = %L and status = %L order by scheduled_at', K, 'scheduled'));
  insert into res values ('I08 the coach''s upcoming calls read by index (R3-7)',
    p !~ 'Seq Scan on coaching_calls' and p ~ 'coaching_calls_coach_scheduled_221', p);

  -- I09 home_screen.dart / checkin_screen.dart: the client's next call
  p := pg_temp.plan_as(U, format('select * from public.coaching_calls where client_id = %L and scheduled_at > now() order by scheduled_at limit 1', U));
  insert into res values ('I09 the client''s next call reads by index (R3-7)',
    p !~ 'Seq Scan on coaching_calls' and p ~ 'coaching_calls_client_scheduled_221', p);

  -- I10 booking_screen.dart: a coach's open slots
  p := pg_temp.plan_as(U, format('select id, slot_time from public.coach_availability where coach_id = %L and is_booked = false and slot_time > now() order by slot_time', K));
  insert into res values ('I10 the booking screen reads a coach''s slots by index (R3-7)',
    p !~ 'Seq Scan on coach_availability' and p ~ 'coach_availability_coach_slot_221', p);

  -- I11 positive control: notifications already had (recipient_id, created_at) before 221
  p := pg_temp.plan_as(U, format('select * from public.notifications where recipient_id = %L order by created_at desc limit 20', U));
  insert into res values ('I11 control: an already-indexed stream is unchanged',
    p !~ 'ERROR', p);
end $$;

-- I12 catalog: every index 221 declares exists, is valid, and leads with the FK column it covers.
with want(tbl, col) as (values
  ('messages','conversation_id'),('conversations','participant_1'),('conversations','participant_2'),
  ('workout_set_logs','user_id'),('workout_logs','user_id'),('weight_logs','user_id'),
  ('body_measurements','user_id'),('progress_photo_logs','user_id'),('habit_logs','user_id'),
  ('workout_feedback','user_id'),('workout_feedback','coach_id'),('coaching_calls','coach_id'),
  ('coaching_calls','client_id'),('coach_availability','coach_id'),('workout_program_assignments','client_id'),
  ('workout_program_assignments','coach_id'),('workout_programs','coach_id'),('program_workouts','program_id'),
  ('client_habits','client_id'),('client_habits','coach_id'),('client_nutrition_plans','coach_id'),
  ('goals','coach_id'),('coach_invites','coach_id'),('coach_video_responses','client_id'),
  ('coach_video_responses','coach_id'),('weekly_feedback','subject_id'),('communications','coach_id'),
  ('coach_reviews','client_id'),('coach_team_members','member_id'),('coach_team_invites','coach_id'),
  ('coach_exercise_media','exercise_id'),('community_posts','user_id'),('post_comments','post_id'),
  ('post_comments','user_id'),('post_reactions','user_id'),('community_group_members','user_id'),
  ('classes','coach_id'),('class_bookings','user_id'),('challenges','coach_id'),
  ('challenge_participants','user_id'),('event_registrations','user_id'),('accountability_pods','coach_id'),
  ('accountability_pod_members','user_id'),('ai_conversations','user_id'),('payments','coach_id'),
  ('stripe_checkout_ledger','user_id')),
missing as (
  select w.tbl||'.'||w.col m from want w
   where not exists (select 1 from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
                      where i.indrelid = ('public.'||w.tbl)::regclass and a.attname = w.col and i.indisvalid))
insert into res select 'I12 all 46 hot-path FKs lead a valid index (catalog)', count(*) = 0,
                       coalesce(string_agg(m, ',' order by m), 'none missing') from missing;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
