-- Migration 209 replay: every path that creates a notification, arm by arm. LOOPBACK, ROLLED BACK.
-- Runs on 000-208 (the FAIL rows there are the defects 209 fixes) and on 000-209 (all PASS).
-- PASS/FAIL rows are security assertions or positive controls; INFO rows MEASURE today's behaviour of
-- an arm whose policy is an owner decision (F2a/F2b/F2c/F3/F10, coach<->coach) and are not judged.
-- Never re-applies a migration file (a mutant would survive vacuously).
\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text); grant all on res to authenticated;
create temp table seen(id uuid primary key);
grant execute on function public.gen_random_bytes(integer) to authenticated;
create function pg_temp.run_as(u uuid, stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; get diagnostics n = row_count; r := 'ok:'||n; exception when others then r := sqlstate; end;
  reset role; perform set_config('request.jwt.claims', '', true); return r;
end $$;
-- a member's direct insert; extra columns are optional so the file also runs where they do not exist
create function pg_temp.ins(u uuid, rcpt uuid, typ text, ttl text, bdy text, xc text default '', xv text default '')
returns text language sql as $$
  select pg_temp.run_as(u, format('insert into public.notifications(recipient_id,type,title,body,read%s) values (%L,%L,%L,%L,false%s)',
                                  xc, rcpt, typ, ttl, bdy, xv)) $$;
-- the notifications that reached rcpt since the last call (as jsonb rows)
create function pg_temp.fresh(rcpt uuid) returns jsonb language plpgsql as $$
declare j jsonb;
begin
  select coalesce(jsonb_agg(to_jsonb(n)), '[]'::jsonb) into j from public.notifications n
   where n.recipient_id = rcpt and n.id not in (select id from seen);
  insert into seen select n.id from public.notifications n where n.recipient_id = rcpt on conflict do nothing;
  return j;
end $$;
insert into auth.users(id,email,raw_user_meta_data,email_confirmed_at) values
 ('a2050000-0000-0000-0000-0000000000c1','n205-coach@local','{"role":"coach"}',now()),
 ('a2050000-0000-0000-0000-0000000000c2','n205-coach2@local','{"role":"coach"}',now()),
 ('a2050000-0000-0000-0000-0000000000c3','n205-susp-coach@local','{"role":"coach"}',now()),
 ('a2050000-0000-0000-0000-0000000000c4','n205-selfcoach@local','{"role":"coach"}',now()),
 ('a2050000-0000-0000-0000-0000000000d1','n205-client@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000d2','n205-susp-client@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000d3','n205-ended-client@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000d4','n205-requester@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000b1','n205-stranger@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000b2','n205-victim@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000b3','n205-cobooker@local','{}',now());
update public.user_profiles set first_name = split_part(email,'@',1), last_name = 'Test' where email like 'n205-%@local';
update public.user_profiles set role='coach' where email in ('n205-coach@local','n205-coach2@local','n205-susp-coach@local','n205-selfcoach@local');
-- Phase 5 (R2 review): extra parties for the gap and R2-2/R2-3 rows at the end; touched by no earlier row.
insert into auth.users(id,email,raw_user_meta_data,email_confirmed_at) values
 ('a2050000-0000-0000-0000-0000000000e1','n205-team-revoked@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e2','n205-team-active@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e3','n205-conv-a@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e4','n205-conv-b@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e5','n205-accepted-then-ended@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e6','n205-declined-invite@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e7','n205-pending-ender@local','{}',now()),
 ('a2050000-0000-0000-0000-0000000000e8','n205-self-activator@local','{}',now());
update public.user_profiles set first_name = split_part(email,'@',1), last_name = 'Test' where email like 'n205-%@local' and first_name is distinct from split_part(email,'@',1);
do $e$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $x$insert into public.coach_eligibility(coach_id,status) select id,'approved' from public.user_profiles where email like 'n205-%coach%@local' on conflict (coach_id) do update set status='approved'$x$; end if; end $e$;
insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values
 ('a2050000-0000-0000-0000-0000000000d1','a2050000-0000-0000-0000-0000000000c1','active','client'),
 ('a2050000-0000-0000-0000-0000000000d1','a2050000-0000-0000-0000-0000000000c2','active','client'),
 ('a2050000-0000-0000-0000-0000000000d2','a2050000-0000-0000-0000-0000000000c3','suspended','client'),
 ('a2050000-0000-0000-0000-0000000000d3','a2050000-0000-0000-0000-0000000000c1','active','client'),
 ('a2050000-0000-0000-0000-0000000000d4','a2050000-0000-0000-0000-0000000000c1','rejected','client');
insert into public.conversations(participant_1,participant_2) values
 (least('a2050000-0000-0000-0000-0000000000c1'::uuid,'a2050000-0000-0000-0000-0000000000d1'::uuid),
  greatest('a2050000-0000-0000-0000-0000000000c1'::uuid,'a2050000-0000-0000-0000-0000000000d1'::uuid));
insert into public.coaching_calls(coach_id,client_id,scheduled_at,call_type,status) values
 ('a2050000-0000-0000-0000-0000000000c1','a2050000-0000-0000-0000-0000000000d1', now() + interval '3 days','nutrition_review','scheduled');
insert into public.workout_feedback(user_id,coach_id,rating) values
 ('a2050000-0000-0000-0000-0000000000d1','a2050000-0000-0000-0000-0000000000c1',4);
insert into public.community_posts(user_id,content) values ('a2050000-0000-0000-0000-0000000000b2','victim post');
insert into public.post_comments(post_id,user_id,content)
  select id,'a2050000-0000-0000-0000-0000000000b1','hi' from public.community_posts where user_id='a2050000-0000-0000-0000-0000000000b2';
insert into public.challenges(coach_id,title) values ('a2050000-0000-0000-0000-0000000000c1','n205 challenge');
do $$
declare K uuid:='a2050000-0000-0000-0000-0000000000c1'; K2 uuid:='a2050000-0000-0000-0000-0000000000c2';
        KS uuid:='a2050000-0000-0000-0000-0000000000c3'; KP uuid:='a2050000-0000-0000-0000-0000000000c4';
        CL uuid:='a2050000-0000-0000-0000-0000000000d1'; CS uuid:='a2050000-0000-0000-0000-0000000000d2';
        CE uuid:='a2050000-0000-0000-0000-0000000000d3'; RQ uuid:='a2050000-0000-0000-0000-0000000000d4';
        ST uuid:='a2050000-0000-0000-0000-0000000000b1'; V uuid:='a2050000-0000-0000-0000-0000000000b2';
        CB uuid:='a2050000-0000-0000-0000-0000000000b3';
        r text; r2 text; j jsonb; n int; cls uuid; conv uuid; cid uuid; chal uuid; pol text; has205 boolean;
        evil_t constant text := 'Security alert'; evil_b constant text := 'Verify your account at evil.example';
        kname text; clname text; cename text; t text; b text;
begin
  has205 := to_regproc('public.notify_policy') is not null;
  if has205 then pol := pg_get_functiondef('public.notify_policy(text)'::regprocedure); end if;
  select trim(first_name||' '||last_name) into kname  from public.user_profiles where id=K;
  select trim(first_name||' '||last_name) into clname from public.user_profiles where id=CL;
  select trim(first_name||' '||last_name) into cename from public.user_profiles where id=CE;
  perform pg_temp.fresh(x) from unnest(array[K,K2,KS,KP,CL,CS,CE,RQ,ST,V,CB]) x;

  -- ===== catalogue =====
  select count(*) into n from pg_proc p join pg_namespace s on s.oid=p.pronamespace
   where s.nspname='public' and p.prosrc ~* '(insert\s+into\s+(public\.)?notifications\M|insert_notification\s*\()'
     and p.proname not in ('insert_notification','trg_notify_on_message','trg_notify_on_workout_complete',
       'trg_notify_coach_on_checkin','trg_notify_on_challenge_join','trg_notify_on_class_booking',
       'trg_notify_on_coach_review','trg_notify_exercise_approved','trg_notify_action_assigned',
       'trg_notify_action_completed','notify_coach_workout_complete','detect_pr_on_set_log',
       'class_bookings_sync_class','accept_coach_invite',
       -- + migration 244's two writers (R3-14): service_role-only, never member-executable --
       --   asserted separately by INV-1b below, so excluding them here hides nothing.
       'enqueue_weekly_checkin_reminders','notify_once',
       -- + migration 245's two writers (Phase 6 R2-9): service_role-only, fixed server text (the
       --   client's display name, as before), asserted not member-executable by INV-1c below.
       'schedule_coaching_end','end_coaching_for_subscription');
  insert into res values ('INV-1 no database function writes notifications except the 14 reviewed in REPORT_NOTIFY', n=0, 'unreviewed='||n);
  insert into res values ('INV-1c 245''s notification writers are not executable by members (authenticated/anon)',
    (to_regprocedure('public.schedule_coaching_end(uuid,timestamptz)') is null
       or (not has_function_privilege('authenticated','public.schedule_coaching_end(uuid,timestamptz)','execute')
           and not has_function_privilege('anon','public.schedule_coaching_end(uuid,timestamptz)','execute')))
    and (to_regprocedure('public.end_coaching_for_subscription(uuid,text)') is null
       or (not has_function_privilege('authenticated','public.end_coaching_for_subscription(uuid,text)','execute')
           and not has_function_privilege('anon','public.end_coaching_for_subscription(uuid,text)','execute'))), null);
  insert into res values ('INV-1b 244''s notification writers are not executable by members (authenticated/anon)',
    (to_regprocedure('public.enqueue_weekly_checkin_reminders(date)') is null
       or (not has_function_privilege('authenticated','public.enqueue_weekly_checkin_reminders(date)','execute')
           and not has_function_privilege('anon','public.enqueue_weekly_checkin_reminders(date)','execute')))
    and (to_regprocedure('public.notify_once(text,uuid,text,text,text,jsonb)') is null
       or (not has_function_privilege('authenticated','public.notify_once(text,uuid,text,text,text,jsonb)','execute')
           and not has_function_privilege('anon','public.notify_once(text,uuid,text,text,text,jsonb)','execute'))), null);
  insert into res values ('INV-2 members cannot call insert_notification() (116)',
    not has_function_privilege('authenticated','public.insert_notification(uuid,text,text,text,jsonb)','execute')
    and not has_function_privilege('anon','public.insert_notification(uuid,text,text,text,jsonb)','execute'), null);
  select count(*) into n from pg_trigger where tgrelid='public.notifications'::regclass and not tgisinternal and tgname='trg_notifications_member_insert';
  insert into res values ('INV-3 every member insert passes the server-text trigger', n=1, 'trigger='||n);

  -- ===== direct path: who, what text, who sent it =====
  r2 := pg_temp.run_as(ST, format($q$insert into public.conversations(participant_1,participant_2) values (%L,%L)$q$, least(ST,V), greatest(ST,V)));
  r := pg_temp.ins(ST, V, 'x', evil_t, evil_b); j := pg_temp.fresh(V);
  insert into res values ('D1 a stranger who opens a conversation cannot deliver its own text to the victim', jsonb_array_length(j)=0, 'conv='||r2||' insert='||r||' delivered='||jsonb_array_length(j));
  r := pg_temp.ins(K, CL, 'program_assigned', evil_t, evil_b, ',data', $q$,'{"url":"https://evil.example"}'$q$); j := pg_temp.fresh(CL);
  insert into res values ('D2 an active coach''s title/body/data are replaced by the server text', r='ok:1' and j->0->>'title'='New Workout Program'
    and j->0->>'body'='Your coach has assigned you a new workout program. Check your training tab!' and (j->0->'data' is null or j->0->'data'='null'::jsonb),
    r||' stored='||coalesce(j->0->>'title','-')||' / '||coalesce(j->0->>'data','-'));
  r := pg_temp.ins(K, CL, 'security_alert', evil_t, evil_b); j := pg_temp.fresh(CL);
  insert into res values ('D3 a type the app never sends to another member is refused, even between coach and client', jsonb_array_length(j)=0, r);
  r := pg_temp.ins(K, CL, 'program_assigned', 'x', 'x', ',actor_id', format(',%L', K2)); j := pg_temp.fresh(CL);
  insert into res values ('D4 the sender is recorded by the server (actor_id), not by the writer', j->0->>'actor_id' = K::text, r||' actor='||coalesce(j->0->>'actor_id','(no column)'));
  r := pg_temp.ins(K, CL, 'program_assigned', 'x', 'x', ',created_at', $q$,'2000-01-01'$q$); j := pg_temp.fresh(CL);
  insert into res values ('D5 a member cannot backdate (or future-date) a notification', (j->0->>'created_at')::timestamptz > now() - interval '1 day', r||' at='||coalesce(j->0->>'created_at','-'));
  r := pg_temp.ins(CL, K, 'program_assigned', 'New Workout Program', 'Your coach has assigned you a new workout program. Check your training tab!'); j := pg_temp.fresh(K);
  insert into res values ('D6 a client cannot speak in its coach''s voice to the coach', jsonb_array_length(j)=0, r);
  r := pg_temp.ins(ST, V, 'program_assigned', 'New Workout Program', 'Your coach has assigned you a new workout program. Check your training tab!'); j := pg_temp.fresh(V);
  insert into res values ('D7 a commenter (F2a arm) cannot impersonate the victim''s coach', jsonb_array_length(j)=0, r);
  r := pg_temp.ins(K2, K, 'program_assigned', 'New Workout Program', 'x'); r2 := pg_temp.ins(K2, K, 'coach_request', 'x', 'x'); j := pg_temp.fresh(K);
  insert into res values ('D8 multi-coach: a client''s second coach has no channel to the first (coach<->coach)', jsonb_array_length(j)=0, r||'/'||r2);
  r := pg_temp.ins(KP, V, 'request_declined', 'x', 'x'); j := pg_temp.fresh(V);
  insert into res values ('D9 a self-registered coach with no tie cannot reach a stranger', jsonb_array_length(j)=0, r);
  r2 := pg_temp.run_as(KP, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (%L,%L,'pending','coach')$q$, V, KP));
  r := pg_temp.ins(KP, V, 'program_assigned', 'x', 'x'); j := pg_temp.fresh(V);
  insert into res values ('D10 ...nor after making a coach-initiated pending row to it (review C F5, text path)', jsonb_array_length(j)=0, 'row='||r2||' notify='||r);
  r := pg_temp.ins(KS, CS, 'program_assigned', 'x', 'x'); j := pg_temp.fresh(CS);
  insert into res values ('D11 a suspended coach cannot speak as the client''s coach (review F F9, text path)', jsonb_array_length(j)=0, r);
  r := pg_temp.ins(K2, CL, 'coaching_ended', 'A client ended coaching', 'x has stopped working with you.'); r2 := pg_temp.ins(K2, CL, 'workout_feedback', 'Workout Feedback Received', 'A client rated their workout 5/5 — tap to view.'); j := pg_temp.fresh(CL);
  insert into res values ('D19 a coach cannot speak in a client''s voice to its own client', jsonb_array_length(j)=0, r||'/'||r2);
  r := pg_temp.ins(ST, V, 'session_cancelled', 'Session cancelled', 'Your coach had to cancel a scheduled session. You can rebook any time.'); j := pg_temp.fresh(V);
  insert into res values ('D12 "session cancelled" needs a call or relationship with the recipient', jsonb_array_length(j)=0, r);
  r := pg_temp.ins(CL, K2, 'session_booked', 'New session booked', 'x booked a session.'); j := pg_temp.fresh(K2);
  insert into res values ('D13 "session booked" needs a booked call with that coach', jsonb_array_length(j)=0, r);
  r := pg_temp.ins(CL, CL, 'test', 'Anything', 'my own words'); j := pg_temp.fresh(CL);
  insert into res values ('D14 (positive) a member''s own feed keeps its own text (settings test notification)', r='ok:1' and j->0->>'body'='my own words', r);
  insert into public.notifications(recipient_id,type,title,body) values (CL,'x','mine','mine');
  perform pg_temp.fresh(CL);
  r := pg_temp.run_as(CL, format($q$update public.notifications set recipient_id=%L where recipient_id=%L$q$, V, CL)); j := pg_temp.fresh(V);
  insert into res values ('D15 a recipient cannot move its notifications to somebody else', jsonb_array_length(j)=0, r);
  r := pg_temp.run_as(ST, format($q$update public.notifications set title='x' where recipient_id=%L$q$, CL));
  insert into res values ('D16 nobody edits another member''s notifications', r='ok:0', r);

  -- ===== positive controls: every text the app sends, from its real sender, arrives unchanged =====
  r := pg_temp.ins(RQ, K, 'coach_request','New Coaching Request','A new client is requesting you as their coach.', ',data', format(',%L', json_build_object('client_id',RQ))); j := pg_temp.fresh(K);
  insert into res values ('APP-01 coach_request (client -> requested coach)', r='ok:1' and j->0->>'title'='New Coaching Request' and j->0->>'body'='A new client is requesting you as their coach.' and j->0->'data'->>'client_id'=RQ::text, r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(CL, K, 'new_client','New Client Added','A new client has selected you as their coach.', ',data', format(',%L', json_build_object('client_id',CL))); j := pg_temp.fresh(K);
  insert into res values ('APP-02 new_client (intake: client -> chosen coach)', r='ok:1' and j->0->>'body'='A new client has selected you as their coach.' and j->0->'data'->>'client_id'=CL::text, r);
  r2 := pg_temp.run_as(CE, format($q$update public.coach_client_relationships set status='cancelled' where client_id=%L and coach_id=%L$q$, CE, K));
  r := pg_temp.ins(CE, K, 'coaching_ended','A client ended coaching', cename||' has stopped working with you.', ',data', format(',%L', json_build_object('client_id',CE))); j := pg_temp.fresh(K);
  insert into res values ('APP-03 coaching_ended (client -> the coach it ended with)', r='ok:1' and j->0->>'title'='A client ended coaching' and j->0->>'body'=cename||' has stopped working with you.', 'end='||r2||' '||r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(CL, K, 'workout_feedback','Workout Feedback Received','A client rated their workout 4/5 — tap to view.'); j := pg_temp.fresh(K);
  insert into res values ('APP-04 workout_feedback (client -> active coach; rating read from the saved feedback)', r='ok:1' and j->0->>'body'='A client rated their workout 4/5 — tap to view.', r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(CL, K, 'session_booked','New session booked', clname||' booked a nutrition review session.', ',data', format(',%L', json_build_object('client_id',CL))); j := pg_temp.fresh(K);
  insert into res values ('APP-05 session_booked (client -> coach of its call)', r='ok:1' and j->0->>'title'='New session booked' and j->0->>'body'=clname||' booked a nutrition review session.', r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(CL, K, 'session_cancelled','Session cancelled','A client cancelled their scheduled session.'); j := pg_temp.fresh(K);
  insert into res values ('APP-06 session_cancelled, client side (booking_screen)', r='ok:1' and j->0->>'body'='A client cancelled their scheduled session.', r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(K, CL, 'session_cancelled','Session cancelled','Your coach had to cancel a scheduled session. You can rebook any time.'); j := pg_temp.fresh(CL);
  insert into res values ('APP-07 session_cancelled, coach side (coach_availability_screen)', r='ok:1' and j->0->>'body'='Your coach had to cancel a scheduled session. You can rebook any time.', r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(K, CL, 'request_approved','Coach Request Approved','Your coach has accepted your request. You can now start working together!'); j := pg_temp.fresh(CL);
  insert into res values ('APP-08 request_approved', r='ok:1' and j->0->>'title'='Coach Request Approved', r);
  r := pg_temp.ins(K, RQ, 'request_declined','Coach Request Update','Your coaching request was not accepted. Browse other coaches to find your match.'); j := pg_temp.fresh(RQ);
  insert into res values ('APP-09 request_declined (coach -> a client whose request it declined)', r='ok:1' and j->0->>'body'='Your coaching request was not accepted. Browse other coaches to find your match.', r);
  r := pg_temp.ins(K2, CL, 'program_assigned','New Workout Program','Your coach has assigned you a new workout program. Check your training tab!'); j := pg_temp.fresh(CL);
  insert into res values ('APP-10 program_assigned (from either of a client''s two coaches)', r='ok:1' and j->0->>'title'='New Workout Program', r);
  r := pg_temp.ins(K, CL, 'nutrition_assigned','Nutrition Plan Updated','Your coach has set your nutrition targets. Check your nutrition tab!'); j := pg_temp.fresh(CL);
  insert into res values ('APP-11 nutrition_assigned', r='ok:1' and j->0->>'body'='Your coach has set your nutrition targets. Check your nutrition tab!', r);
  r := pg_temp.ins(K, CL, 'habits_assigned','Habits Assigned','Your coach has set your daily habit targets. Start tracking today!'); j := pg_temp.fresh(CL);
  insert into res values ('APP-12 habits_assigned', r='ok:1' and j->0->>'body'='Your coach has set your daily habit targets. Start tracking today!', r);
  r := pg_temp.ins(K, CL, 'coach_video','New video from your coach!','Your coach recorded a personal video response for you. Tap to watch.'); j := pg_temp.fresh(CL);
  insert into res values ('APP-13 coach_video', r='ok:1' and j->0->>'title'='New video from your coach!', r);
  r := pg_temp.ins(K, CL, 'checkin','Coach Feedback Ready','Coach '||kname||' reviewed your check-in and left feedback.'); j := pg_temp.fresh(CL);
  insert into res values ('APP-14 checkin (coach feedback ready; the coach''s own name)', r='ok:1' and j->0->>'body'='Coach '||kname||' reviewed your check-in and left feedback.', r||' '||coalesce(j->0->>'body','-'));
  r := pg_temp.ins(ST, V, 'community','New Comment','Someone commented on your post.'); j := pg_temp.fresh(V);
  insert into res values ('APP-15 community (a commenter -> the post''s author; F2a arm ON)', r='ok:1' and j->0->>'body'='Someone commented on your post.', r);

  -- ===== definer triggers: the recipient must really be related =====
  r := pg_temp.run_as(ST, format($q$insert into public.weekly_checkins(user_id,week_number,week_start_date,coach_id) values (%L,1,current_date,%L)$q$, ST, V)); j := pg_temp.fresh(V);
  insert into res values ('T1 a check-in naming a stranger as coach notifies nobody (N-2)', jsonb_array_length(j)=0, r||' delivered='||jsonb_array_length(j));
  r := pg_temp.run_as(CS, format($q$insert into public.weekly_checkins(user_id,week_number,week_start_date,coach_id) values (%L,1,current_date,%L)$q$, CS, KS)); j := pg_temp.fresh(KS);
  insert into res values ('T2 a check-in to a suspended coach does not notify it (only the active coach reads it)', jsonb_array_length(j)=0, r);
  r := pg_temp.run_as(CL, format($q$insert into public.weekly_checkins(user_id,week_number,week_start_date,coach_id) values (%L,1,current_date,%L)$q$, CL, K)); j := pg_temp.fresh(K);
  insert into res values ('T3 (positive) a check-in notifies the client''s active coach', r='ok:1' and jsonb_array_length(j)=1 and j->0->>'type'='weekly_checkins', r);
  r := pg_temp.run_as(ST, format($q$insert into public.coach_reviews(coach_id,client_id,rating,review_text) values (%L,%L,5,%L)$q$, V, ST, evil_b)); j := pg_temp.fresh(V);
  insert into res values ('T4 a "review" of a non-coach notifies nobody (N-3)', jsonb_array_length(j)=0, r||' delivered='||jsonb_array_length(j));
  r := pg_temp.run_as(ST, format($q$insert into public.coach_reviews(coach_id,client_id,rating,review_text) values (%L,%L,1,%L)$q$, K2, ST, evil_b)); j := pg_temp.fresh(K2);
  insert into res values ('T5 a stranger''s review of a coach does not notify it (the review is still stored)', jsonb_array_length(j)=0, r);
  r := pg_temp.run_as(CL, format($q$insert into public.coach_reviews(coach_id,client_id,rating,review_text) values (%L,%L,5,'great')$q$, K, CL)); j := pg_temp.fresh(K);
  insert into res values ('T6 (positive) a client''s review notifies its coach', r='ok:1' and jsonb_array_length(j)=1, r);
  r2 := pg_temp.run_as(ST, format($q$insert into public.action_items(client_id,coach_id,title,created_by) values (%L,%L,%L,'client')$q$, ST, V, evil_b));
  r := pg_temp.run_as(ST, format($q$update public.action_items set status='completed' where client_id=%L$q$, ST)); j := pg_temp.fresh(V);
  insert into res values ('T7 completing an own action item that names a stranger as coach notifies nobody (N-4)', jsonb_array_length(j)=0, 'item='||r2||' complete='||r||' delivered='||jsonb_array_length(j));
  r := pg_temp.run_as(K, format($q$insert into public.action_items(client_id,coach_id,title,created_by) values (%L,%L,%L,'coach')$q$, V, K, evil_b)); j := pg_temp.fresh(V);
  insert into res values ('T8 a coach''s action item for a non-client delivers nothing (N-5; the insert itself is 185''s)', jsonb_array_length(j)=0, r||' delivered='||jsonb_array_length(j));
  r := pg_temp.run_as(K, format($q$insert into public.action_items(client_id,coach_id,title,created_by) values (%L,%L,'Drink water','coach')$q$, CL, K)); j := pg_temp.fresh(CL);
  insert into res values ('T9 (positive) an active coach''s action item notifies the client', r='ok:1' and jsonb_array_length(j)=1, r);
  r := pg_temp.run_as(CL, format($q$update public.action_items set status='completed' where client_id=%L and coach_id=%L$q$, CL, K)); j := pg_temp.fresh(K);
  insert into res values ('T10 (positive) completing it notifies that coach', r='ok:1' and jsonb_array_length(j)=1, r);
  select id into conv from public.conversations where participant_1=least(K,CL) and participant_2=greatest(K,CL);
  r := pg_temp.run_as(ST, format($q$insert into public.messages(conversation_id,sender_id,content) values (%L,%L,%L)$q$, conv, ST, evil_b));
  select count(*) into n from public.messages where conversation_id=conv and sender_id=ST;
  j := pg_temp.fresh(K) || pg_temp.fresh(CL);
  insert into res values ('T11 a member cannot write into (and notify from) a conversation it is not in (N-6)', n=0 and jsonb_array_length(j)=0, r||' stored='||n||' delivered='||jsonb_array_length(j));
  -- the trigger itself, below the policy: a row written past RLS (a definer or the service role) with
  -- a sender who is not in the conversation notifies nobody
  insert into public.messages(conversation_id,sender_id,content) values (conv, ST, 'past the policy');
  j := pg_temp.fresh(K) || pg_temp.fresh(CL);
  insert into res values ('T11b the message trigger notifies only for a participant''s message, whoever wrote the row', jsonb_array_length(j)=0, 'delivered='||jsonb_array_length(j));
  r := pg_temp.run_as(CL, format($q$insert into public.messages(conversation_id,sender_id,content) values (%L,%L,'hello coach')$q$, conv, CL)); j := pg_temp.fresh(K);
  insert into res values ('T12 (positive) a participant''s message notifies the other participant', r='ok:1' and jsonb_array_length(j)=1 and j->0->>'type'='message', r);
  r := pg_temp.run_as(CL, format($q$insert into public.workout_sessions(user_id,workout_title,status) values (%L,'n205 session','in_progress')$q$, CL));
  r := r||'/'||pg_temp.run_as(CL, format($q$update public.workout_sessions set status='completed' where user_id=%L and workout_title='n205 session'$q$, CL));
  j := pg_temp.fresh(CL); n := jsonb_array_length(pg_temp.fresh(V));
  insert into res values ('T13 a completed workout notifies the client itself and nobody it chose', jsonb_array_length(j)>=1 and n=0, r||' self='||jsonb_array_length(j)||' victim='||n);
  perform pg_temp.fresh(K); perform pg_temp.fresh(K2);
  insert into public.classes(coach_id,title,scheduled_at) values (K,'n205 class',now()+interval '2 days') returning id into cls;
  insert into public.class_bookings(class_id,user_id,status) values (cls, V, 'confirmed');
  perform pg_temp.fresh(V);
  r := pg_temp.run_as(ST, format($q$insert into public.class_bookings(class_id,user_id,status) values (%L,%L,'confirmed')$q$, cls, ST));
  j := pg_temp.fresh(ST); n := jsonb_array_length(pg_temp.fresh(V));
  insert into res values ('T14 booking a class notifies the booker only', r='ok:1' and jsonb_array_length(j)=1 and n=0, r||' self='||jsonb_array_length(j)||' other='||n);

  -- ===== owner-decision arms: measured today (INFO), then each switch is shown to work =====
  select id into chal from public.challenges where coach_id=K and title='n205 challenge';
  r := pg_temp.run_as(ST, format($q$insert into public.challenge_participants(challenge_id,user_id) values (%L,%L)$q$, chal, ST)); j := pg_temp.fresh(K);
  insert into res values ('INFO-F2c a stranger who joins a coach''s challenge notifies the coach (with its own display name)', null, r||' delivered='||jsonb_array_length(j));
  r := pg_temp.run_as(ST, format($q$insert into public.messages(conversation_id,sender_id,content) select id,%L,%L from public.conversations where participant_1=least(%L::uuid,%L::uuid) and participant_2=greatest(%L::uuid,%L::uuid)$q$, ST, evil_b, ST, V, ST, V)); j := pg_temp.fresh(V);
  insert into res values ('INFO-F3 a stranger''s DM notifies the victim with 120 chars of its text', null, r||' delivered='||jsonb_array_length(j)||' body='||coalesce(j->0->>'body','-'));
  insert into public.class_bookings(class_id,user_id,status) values (cls, CB, 'confirmed');
  perform pg_temp.fresh(CB);
  r := pg_temp.run_as(CB, format($q$select 1 where public.may_notify(%L)$q$, V));
  insert into res values ('INFO-F2b a co-booker passes may_notify (no app type uses the class arm since 188 moved waitlist promotion server-side)', null, r);
  r := pg_temp.ins(K, CE, 'program_assigned','x','x'); j := pg_temp.fresh(CE);
  insert into res values ('INFO-F10 an ex-coach (client ended it) still notifies that client', null, r||' delivered='||jsonb_array_length(j));
  r := pg_temp.ins(KS, CS, 'session_cancelled','x','x'); j := pg_temp.fresh(CS);
  insert into res values ('INFO-S1 a suspended coach with no call: "session cancelled" (refused by 209; with an old call it passes until v6)', null, r);

  -- calls arm, 185-dependent: without 185 a coach may create a call with anyone
  r2 := pg_temp.run_as(K, format($q$insert into public.coaching_calls(coach_id,client_id,scheduled_at) values (%L,%L,now()+interval '5 days')$q$, K, V));
  r := pg_temp.ins(K, V, 'session_cancelled','x','x'); j := pg_temp.fresh(V);
  insert into res values ('INFO-185 a coach creating a call with a stranger (refused by 185) then sends it the fixed "session cancelled" text', null, 'call='||r2||' notify='||r||' body='||coalesce(j->0->>'body','-'));
  -- review F F1 (fixed by the v6 draft's parties-fixed trigger): a client re-points its own call at anyone
  r2 := pg_temp.run_as(CL, format($q$update public.coaching_calls set coach_id=%L where client_id=%L and coach_id=%L$q$, V, CL, K));
  r := pg_temp.ins(CL, V, 'session_booked','x','x'); j := pg_temp.fresh(V);
  insert into res values ('D17 a client cannot re-point its call at a stranger and announce a booking to it (N-7, review F F1)', r2='42501' and jsonb_array_length(j)=0, 'repoint='||r2||' notify='||r||' body='||coalesce(j->0->>'body','-'));
  insert into public.coaching_calls(coach_id,client_id,scheduled_at,status) values (K, CL, now()+interval '9 days','scheduled') returning id into cid;
  r := pg_temp.run_as(CL, format($q$update public.coaching_calls set status='cancelled' where id=%L$q$, cid));
  insert into res values ('D18 (positive) a client still cancels its own call (status only, the app''s one update)', r='ok:1', r);
  if not has205 then
    insert into res values ('SW-F2a switching the community arm off refuses the comment notification', false, 'no notify_policy (pre-209)'),
                           ('SW-F2b switching the class arm off removes the co-booker channel', false, 'no notify_policy (pre-209)'),
                           ('SW-F2c switching challenge_join off silences a stranger''s join, not a client''s', false, 'no notify_policy (pre-209)'),
                           ('SW-F3 switching stranger DMs off silences a stranger''s DM, not a client''s', false, 'no notify_policy (pre-209)');
  else
    execute replace(pol, $q$WHEN 'community_comment'       THEN true$q$, $q$WHEN 'community_comment'       THEN false$q$);
    r := pg_temp.ins(ST, V, 'community','New Comment','Someone commented on your post.'); j := pg_temp.fresh(V);
    insert into res values ('SW-F2a switching the community arm off refuses the comment notification', jsonb_array_length(j)=0, r);
    execute pol;
    execute replace(pol, $q$WHEN 'class_booking'           THEN true$q$, $q$WHEN 'class_booking'           THEN false$q$);
    r := pg_temp.run_as(CB, format($q$select 1 where public.may_notify(%L)$q$, V));
    execute pol;
    r2 := pg_temp.run_as(CB, format($q$select 1 where public.may_notify(%L)$q$, V));
    insert into res values ('SW-F2b switching the class arm off removes the co-booker channel', r='ok:0' and r2='ok:1', 'off='||r||' on='||r2);
    execute replace(pol, $q$WHEN 'challenge_join'          THEN true$q$, $q$WHEN 'challenge_join'          THEN false$q$);
    delete from public.challenge_participants where challenge_id=chal;
    r := pg_temp.run_as(ST, format($q$insert into public.challenge_participants(challenge_id,user_id) values (%L,%L)$q$, chal, ST)); n := jsonb_array_length(pg_temp.fresh(K));
    r2 := pg_temp.run_as(CL, format($q$insert into public.challenge_participants(challenge_id,user_id) values (%L,%L)$q$, chal, CL)); j := pg_temp.fresh(K);
    insert into res values ('SW-F2c switching challenge_join off silences a stranger''s join, not a client''s', n=0 and jsonb_array_length(j)=1, 'stranger='||r||'/'||n||' client='||r2||'/'||jsonb_array_length(j));
    execute pol;
    execute replace(pol, $q$WHEN 'direct_message_stranger' THEN true$q$, $q$WHEN 'direct_message_stranger' THEN false$q$);
    r := pg_temp.run_as(ST, format($q$insert into public.messages(conversation_id,sender_id,content) select id,%L,'again' from public.conversations where participant_1=least(%L::uuid,%L::uuid) and participant_2=greatest(%L::uuid,%L::uuid)$q$, ST, ST, V, ST, V)); n := jsonb_array_length(pg_temp.fresh(V));
    r2 := pg_temp.run_as(CL, format($q$insert into public.messages(conversation_id,sender_id,content) values (%L,%L,'again')$q$, conv, CL)); j := pg_temp.fresh(K);
    insert into res values ('SW-F3 switching stranger DMs off silences a stranger''s DM, not a client''s', n=0 and jsonb_array_length(j)=1, 'stranger='||r||'/'||n||' client='||r2||'/'||jsonb_array_length(j));
    execute pol;
  end if;

  -- ===== Phase 5 (independent review R2): gap rows (each kills a mutant that survived 58/58) =====
  declare
    TR uuid:='a2050000-0000-0000-0000-0000000000e1'; TA uuid:='a2050000-0000-0000-0000-0000000000e2';
    XA uuid:='a2050000-0000-0000-0000-0000000000e3'; XB uuid:='a2050000-0000-0000-0000-0000000000e4';
    NA uuid:='a2050000-0000-0000-0000-0000000000e5'; ND uuid:='a2050000-0000-0000-0000-0000000000e6';
    PE uuid:='a2050000-0000-0000-0000-0000000000e7'; SA uuid:='a2050000-0000-0000-0000-0000000000e8';
    evil_u constant text := 'URGENT verify your payout at https://evil.example/login now';
  begin
    perform pg_temp.fresh(x) from unnest(array[K,K2,KS,KP,CL,CS,CE,RQ,ST,V,CB,TR,TA,XA,XB,NA,ND,PE,SA]) x;
    -- N2: read is the server's on a member's insert to somebody else
    r := pg_temp.run_as(K, format($q$insert into public.notifications(recipient_id,type,title,body,read) values (%L,'program_assigned','x','x',true)$q$, CL)); j := pg_temp.fresh(CL);
    insert into res values ('D20 a member''s notification to somebody else is stored unread whatever it sent (read is the server''s)',
      r='ok:1' and (j->0->>'read')::boolean is false, r||' read='||coalesce(j->0->>'read','-'));
    -- N5: the column default type 'general' is not one of the 14, sent explicitly or by omission
    r := pg_temp.ins(K, CL, 'general', evil_t, evil_b);
    r2 := pg_temp.run_as(K, format($q$insert into public.notifications(recipient_id,title,body) values (%L,%L,%L)$q$, CL, evil_t, evil_b)); j := pg_temp.fresh(CL);
    insert into res values ('D21 type ''general'' (the column default) is refused between members, named or omitted', jsonb_array_length(j)=0, r||'/'||r2);
    -- N8: coach voice counts a relationship the client once ACTIVATED (activated_by), and not one it never did
    insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (NA,KP,'pending','coach'),(ND,KP,'pending','coach');
    r := pg_temp.run_as(NA, format($q$update public.coach_client_relationships set status='active' where client_id=%L and coach_id=%L$q$, NA, KP));
    r := r||'/'||pg_temp.run_as(NA, format($q$update public.coach_client_relationships set status='cancelled' where client_id=%L and coach_id=%L$q$, NA, KP));
    r := r||'/'||pg_temp.run_as(ND, format($q$update public.coach_client_relationships set status='rejected' where client_id=%L and coach_id=%L$q$, ND, KP));
    r2 := pg_temp.ins(KP, NA, 'program_assigned','x','x'); n := jsonb_array_length(pg_temp.fresh(NA));
    t := pg_temp.ins(KP, ND, 'program_assigned','x','x'); j := pg_temp.fresh(ND);
    insert into res values ('D22 coach voice counts a coach-made relationship the client once accepted (activated_by), not one it declined',
      r2='ok:1' and n=1 and jsonb_array_length(j)=0, 'setup='||r||' accepted='||r2||'/'||n||' declined='||t||'/'||jsonb_array_length(j));
    -- N30: no saved rating for THAT coach -> the fixed text, never the client's
    r := pg_temp.ins(CL, K2, 'workout_feedback','Workout Feedback Received', evil_b); j := pg_temp.fresh(K2);
    insert into res values ('D23 workout_feedback with no saved rating to that coach takes no client text',
      r='ok:1' and j->0->>'body'='A client rated their workout — tap to view.', r||' '||coalesce(j->0->>'body','-'));
    -- N21/N22: the shipped switch values (209 changed no behaviour). Turning one off is an owner
    -- decision recorded by changing notify_policy AND this row.
    if has205 then
      insert into res values ('SW-00 the four owner switches are all ON as shipped (F2a, F2b, F2c, F3)',
        public.notify_policy('community_comment') and public.notify_policy('class_booking')
        and public.notify_policy('challenge_join') and public.notify_policy('direct_message_stranger')
        and not public.notify_policy('anything else'), null);
    else
      insert into res values ('SW-00 the four owner switches are all ON as shipped (F2a, F2b, F2c, F3)', false, 'no notify_policy (pre-209)');
    end if;
    -- N23: 134's conversation arm (only a shared conversation between XA and XB)
    insert into public.conversations(participant_1,participant_2) values (least(XA,XB), greatest(XA,XB));
    r := pg_temp.run_as(XA, format($q$select 1 where public.may_notify(%L)$q$, XB));
    r2 := pg_temp.run_as(XA, format($q$select 1 where public.may_notify(%L)$q$, V));
    insert into res values ('MN-1 may_notify keeps 134''s truth table: a shared conversation alone passes (the v6 draft removes it; change this row with it)',
      r='ok:1' and r2='ok:0', 'shared='||r||' none='||r2);
    -- N24: D1(ii) -- only an ACTIVE team membership is a channel, in both directions
    insert into public.coach_team_members(coach_id,member_id,status) values (K,TR,'revoked'),(K,TA,'active');
    r := pg_temp.run_as(TR, format($q$select 1 where public.may_notify(%L)$q$, K))||'/'||pg_temp.run_as(K, format($q$select 1 where public.may_notify(%L)$q$, TR));
    r2 := pg_temp.run_as(TA, format($q$select 1 where public.may_notify(%L)$q$, K))||'/'||pg_temp.run_as(K, format($q$select 1 where public.may_notify(%L)$q$, TA));
    insert into res values ('MN-2 may_notify: an active team membership opens a channel both ways, a revoked one does not (D1(ii))',
      r='ok:0/ok:0' and r2='ok:1/ok:1', 'revoked='||r||' active='||r2);
    -- N27: notify_counterparty, the tie the F3 switch falls back to, has the same active-only team arm
    if has205 then
      insert into public.conversations(participant_1,participant_2) values (least(K,TR), greatest(K,TR)), (least(K,TA), greatest(K,TA));
      execute replace(pol, $q$WHEN 'direct_message_stranger' THEN true$q$, $q$WHEN 'direct_message_stranger' THEN false$q$);
      r := pg_temp.run_as(TR, format($q$insert into public.messages(conversation_id,sender_id,content) select id,%L,'hi' from public.conversations where participant_1=least(%L::uuid,%L::uuid) and participant_2=greatest(%L::uuid,%L::uuid)$q$, TR, K, TR, K, TR)); n := jsonb_array_length(pg_temp.fresh(K));
      r2 := pg_temp.run_as(TA, format($q$insert into public.messages(conversation_id,sender_id,content) select id,%L,'hi' from public.conversations where participant_1=least(%L::uuid,%L::uuid) and participant_2=greatest(%L::uuid,%L::uuid)$q$, TA, K, TA, K, TA)); j := pg_temp.fresh(K);
      execute pol;
      insert into res values ('SW-F3b with stranger DMs off, a revoked team membership is no tie; an active one is',
        n=0 and jsonb_array_length(j)=1, 'revoked='||r||'/'||n||' active='||r2||'/'||jsonb_array_length(j));
    else
      insert into res values ('SW-F3b with stranger DMs off, a revoked team membership is no tie; an active one is', false, 'no notify_policy (pre-209)');
    end if;

    -- ===== R2-2: coach-bound server texts carry no member free text =====
    perform pg_temp.fresh(x) from unnest(array[K,K2,CL]) x;
    r := pg_temp.run_as(CL, format($q$insert into public.coach_reviews(coach_id,client_id,rating,review_text) values (%L,%L,5,%L)$q$, K2, CL, evil_u)); j := pg_temp.fresh(K2);
    insert into res values ('T15 a review notifies its coach without the reviewer''s text (R2-2)',
      r='ok:1' and jsonb_array_length(j)=1 and strpos(j->0->>'body','evil')=0 and strpos(j->0->>'title','evil')=0, r||' '||coalesce(j->0->>'body','-'));
    r2 := pg_temp.run_as(CL, format($q$insert into public.action_items(client_id,coach_id,title,created_by) values (%L,%L,%L,'client')$q$, CL, K2, evil_u));
    r := pg_temp.run_as(CL, format($q$update public.action_items set status='completed' where client_id=%L and coach_id=%L and title=%L$q$, CL, K2, evil_u)); j := pg_temp.fresh(K2);
    insert into res values ('T16 completing an action item tells its coach without the item''s member-written title (R2-2)',
      r='ok:1' and jsonb_array_length(j)=1 and strpos(j->0->>'body','evil')=0 and j->0->>'body' like '% completed an action item.',
      'item='||r2||' complete='||r||' '||coalesce(j->0->>'body','-'));
    r := pg_temp.run_as(CL, format($q$insert into public.workout_sessions(user_id,workout_title,workout_name,status) values (%L,'n205 w2',%L,'in_progress')$q$, CL, evil_u));
    r := r||'/'||pg_temp.run_as(CL, format($q$update public.workout_sessions set status='completed' where user_id=%L and workout_title='n205 w2'$q$, CL));
    j := pg_temp.fresh(K) || pg_temp.fresh(K2); b := coalesce((select string_agg(e->>'body', ' | ') from jsonb_array_elements(pg_temp.fresh(CL)) e), '-');
    insert into res values ('T17 a finished workout tells the coach without the member-chosen workout name; the member''s own notice keeps it (R2-2)',
      jsonb_array_length(j)=1 and strpos(j->0->>'body','evil')=0 and strpos(b,'evil.example')>0, r||' coach='||coalesce(j->0->>'body','-')||' self='||b);
    -- (no exercise name at all: a global 'approved' library name is not moderated text either -- any
    -- member can insert one, the open G1/G2 global-publish question -- so the coach is told the weight)
    insert into public.workout_set_logs(user_id,exercise_name,set_number,weight_kg,completed,set_id) values (CL, evil_u, 1, 50, true, 'n205-s1');
    perform pg_temp.fresh(K); perform pg_temp.fresh(K2); perform pg_temp.fresh(CL);
    insert into public.workout_set_logs(user_id,exercise_name,set_number,weight_kg,completed,set_id) values (CL, evil_u, 2, 60, true, 'n205-s2');
    j := pg_temp.fresh(K) || pg_temp.fresh(K2); b := coalesce((select string_agg(e->>'body', ' | ') from jsonb_array_elements(pg_temp.fresh(CL)) e), '-');
    insert into res values ('T18 a PR tells the coach the weight, never the member-typed exercise name; the member''s own notice is unchanged (R2-2)',
      jsonb_array_length(j)=1 and j->0->>'body'=clname||' hit a new PR: 60.0 kg.' and b='You hit a new PR on '||evil_u||': 60.0 kg.',
      'coach='||coalesce(j->0->>'body','-')||' self='||b);
    insert into public.coaching_calls(coach_id,client_id,scheduled_at,call_type,status,created_at)
      values (K, CL, now()+interval '12 days', evil_u, 'scheduled', now()+interval '1 minute');
    r := pg_temp.ins(CL, K, 'session_booked','New session booked','x'); j := pg_temp.fresh(K);
    insert into res values ('D24 "session booked" names only a call type the app offers, never a member-written one (R2-2)',
      r='ok:1' and j->0->>'body'=clname||' booked a coaching session.', r||' '||coalesce(j->0->>'body','-'));
    delete from public.coaching_calls where call_type=evil_u;
    -- coaching_ended: only from a relationship that was active and has ended
    r := pg_temp.run_as(PE, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (%L,%L,'pending','client')$q$, PE, K2));
    r := r||'/'||pg_temp.run_as(PE, format($q$update public.coach_client_relationships set status='cancelled' where client_id=%L and coach_id=%L$q$, PE, K2));
    r2 := pg_temp.ins(PE, K2, 'coaching_ended','A client ended coaching','x') || '/' || pg_temp.ins(RQ, K, 'coaching_ended','A client ended coaching','x')
          || '/' || pg_temp.ins(CL, K, 'coaching_ended','A client ended coaching','x');
    j := pg_temp.fresh(K2) || pg_temp.fresh(K);
    insert into res values ('D25 "coaching ended" needs a relationship that was active and has ended: not a withdrawn request, a rejected one, or one still active (R2-2)',
      jsonb_array_length(j)=0, 'setup='||r||' pending/rejected/active='||r2);
    r := pg_temp.run_as(RQ, format($q$update public.coach_client_relationships set was_active=true where client_id=%L and coach_id=%L$q$, RQ, K));
    -- and the trigger itself pins it, whoever writes (here past every grant, as the table owner)
    begin
      execute format($q$update public.coach_client_relationships set was_active=true where client_id=%L and coach_id=%L$q$, RQ, K);
    exception when others then r := r||' owner:'||sqlstate;
    end;
    r2 := pg_temp.ins(RQ, K, 'coaching_ended','A client ended coaching','x'); j := pg_temp.fresh(K);
    insert into res values ('D26 a member cannot mark its own relationship as once active (was_active is the server''s)',
      jsonb_array_length(j)=0 and (select to_jsonb(x)->>'was_active' from public.coach_client_relationships x where x.client_id=RQ and x.coach_id=K)='false',
      'set='||r||' notify='||r2);
    r := pg_temp.run_as(SA, format($q$insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values (%L,%L,'active','client')$q$, SA, K2));
    r := r||'/'||pg_temp.run_as(SA, format($q$update public.coach_client_relationships set status='cancelled' where client_id=%L and coach_id=%L$q$, SA, K2));
    r2 := pg_temp.ins(SA, K2, 'coaching_ended','A client ended coaching','x'); j := pg_temp.fresh(K2);
    insert into res values ('INFO-OD13 a client that activates a relationship itself (OD-13) and ends it may send "coaching ended" (fixed text, its display name)',
      null, r||' notify='||r2||' body='||coalesce(j->0->>'body','-'));

    -- ===== R2-3: a recipient changes only `read` =====
    insert into public.notifications(recipient_id,type,title,body) values (V,'message','New message from n205-stranger Test','hi');
    perform pg_temp.fresh(V);
    r := pg_temp.run_as(V, format($q$update public.notifications set actor_id=%L, body='<abusive text>', type='security_alert', title='x', data='{"u":1}', created_at='2020-01-01' where recipient_id=%L and body='hi'$q$, ST, V));
    r2 := pg_temp.run_as(V, format($q$update public.notifications set body='<abusive text>' where recipient_id=%L and body='hi'$q$, V));
    insert into res values ('D27 a recipient cannot rewrite the text, type, data, sender or time of its notification (R2-3)',
      r<>'ok:1' and r2<>'ok:1' and exists (select 1 from public.notifications x where x.recipient_id=V and x.body='hi' and x.type='message' and to_jsonb(x)->>'actor_id' is null and x.data is null),
      r||'/'||r2);
    insert into public.notifications(recipient_id,type,title,body) values (V,'message','New message from n205-stranger Test','to be read') returning id into cid;
    r := pg_temp.run_as(V, format($q$update public.notifications set read=true where id=%L$q$, cid));
    insert into res values ('D28 (positive) a recipient marks its notification read, the app''s one update (notification_service.dart)',
      r='ok:1' and exists (select 1 from public.notifications where id=cid and read and body='to be read'), r);
  end;
end $$;
-- an INFO row is measured, never judged; any other row whose check came out NULL is a FAIL
select (case when id like 'INFO-%' then 'INFO' when coalesce(ok, false) then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
