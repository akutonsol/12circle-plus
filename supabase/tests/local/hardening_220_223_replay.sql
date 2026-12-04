-- Migrations 220-223 regression (Phase 5 hardening, 2026-12-03; reviews R1 and R3).
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
--
--   220  a member cannot DELETE evidence: a client never deletes its calls; a completed workout
--        session and a paid / checked-in / attended registration are kept (R1-1, R3-1)
--   221  a coaching relationship has two different parties, as a CHECK (R1-8)
--   222  an event's capacity is enforced for members and current_registered is maintained (R3-10)
--   223  a conversation's preview is the last message sent, not a participant's write (R3-17)
--
-- Client writes run as `authenticated` with JWT claims (RLS on), in the app's own shape where the
-- app has one. Every refusal is checked by the table's state, and has a positive control.
-- On 000-219 (candidate c2bf035) the refusal rows FAIL: that is the reproduction.
-- The concurrent last-seat race (222) is in hardening_220_223_replay.sh (needs two sessions).
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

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

create function pg_temp.run_svc(stmt text) returns text language plpgsql as $$
declare r text; n int;
begin
  begin execute stmt; get diagnostics n = row_count; r := 'ok/n='||n;
  exception when others then r := sqlstate || ':' || left(sqlerrm, 70); end;
  return r;
end $$;

-- Fixtures (service path).  K coach · C K's client · M, M2, M3 members · V vendor
insert into auth.users(id,email) values
  ('f2200000-0000-0000-0000-0000000000c1','hd-coach@local'),
  ('f2200000-0000-0000-0000-0000000000b1','hd-client@local'),
  ('f2200000-0000-0000-0000-0000000000a1','hd-member@local'),
  ('f2200000-0000-0000-0000-0000000000a2','hd-member2@local'),
  ('f2200000-0000-0000-0000-0000000000a3','hd-member3@local'),
  ('f2200000-0000-0000-0000-0000000000e1','hd-vendor@local')
on conflict (id) do nothing;
update public.user_profiles set role='coach'  where id='f2200000-0000-0000-0000-0000000000c1';
update public.user_profiles set role='vendor' where id='f2200000-0000-0000-0000-0000000000e1';
update public.user_profiles set role='client' where id in ('f2200000-0000-0000-0000-0000000000b1','f2200000-0000-0000-0000-0000000000a1','f2200000-0000-0000-0000-0000000000a2','f2200000-0000-0000-0000-0000000000a3');
do $elig$ begin if to_regclass('public.coach_eligibility') is not null then
  execute $q$insert into public.coach_eligibility(coach_id, status) values ('f2200000-0000-0000-0000-0000000000c1','approved')
             on conflict (coach_id) do update set status = 'approved'$q$; end if; end $elig$;
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by)
values ('f2200000-0000-0000-0000-0000000000c1','f2200000-0000-0000-0000-0000000000b1','active','coach');
insert into public.coach_availability(id,coach_id,slot_time,duration_minutes,is_booked) values
  ('f2200000-0000-0000-0000-0000000005a1','f2200000-0000-0000-0000-0000000000c1', now()+interval '2 days', 30, false),
  ('f2200000-0000-0000-0000-0000000005a2','f2200000-0000-0000-0000-0000000000c1', now()+interval '3 days', 30, false),
  ('f2200000-0000-0000-0000-0000000005a3','f2200000-0000-0000-0000-0000000000c1', now()+interval '4 days', 30, false);

-- ============================================================================================
-- 220 · a member cannot delete evidence (R1-1, R3-1)
-- ============================================================================================
do $$
declare
  K  constant uuid := 'f2200000-0000-0000-0000-0000000000c1';
  C  constant uuid := 'f2200000-0000-0000-0000-0000000000b1';
  M  constant uuid := 'f2200000-0000-0000-0000-0000000000a1';
  V  constant uuid := 'f2200000-0000-0000-0000-0000000000e1';
  c1 constant uuid := 'f2200000-0000-0000-0000-00000000ca01';
  c2 constant uuid := 'f2200000-0000-0000-0000-00000000ca02';
  c3 constant uuid := 'f2200000-0000-0000-0000-00000000ca03';
  ev constant uuid := 'f2200000-0000-0000-0000-00000000ee01';
  r text; x text; n int; sid uuid; pay uuid;
  book constant text := $q$insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,duration_minutes,call_type,status) values (%L,%L,%L,%L,(select slot_time from public.coach_availability where id=%L),30,'check_in','scheduled')$q$;
begin
  -- the app's booking, then the coach records the call completed
  r := pg_temp.run_as(C, format(book, c1, C, K, 'f2200000-0000-0000-0000-0000000005a1', 'f2200000-0000-0000-0000-0000000005a1'));
  x := pg_temp.run_as(K, format($q$update public.coaching_calls set status='completed' where id=%L$q$, c1));
  -- D01 the client deletes the completed call (211 refuses its cancel; 187 would reopen the slot)
  r := r||' / '||x||' / '||pg_temp.run_as(C, format($q$delete from public.coaching_calls where id=%L$q$, c1));
  select count(*) into n from public.coaching_calls c join public.coach_availability s on s.id=c.availability_slot_id
   where c.id=c1 and c.status='completed' and s.is_booked;
  insert into res values ('D01 a client cannot delete a call its coach marked completed; the slot stays held (R1-1)', n=1 and r like 'ok/n=1 / ok/n=1 / ok/n=0', r||' kept_and_held='||n);
  -- D02 ... nor a scheduled one (the app never deletes calls: cancel is a status)
  r := pg_temp.run_as(C, format(book, c2, C, K, 'f2200000-0000-0000-0000-0000000005a2', 'f2200000-0000-0000-0000-0000000005a2'));
  r := r||' / '||pg_temp.run_as(C, format($q$delete from public.coaching_calls where id=%L$q$, c2));
  select count(*) into n from public.coaching_calls where id=c2;
  insert into res values ('D02 a client cannot delete its scheduled call either (R1-1)', n=1 and r='ok/n=1 / ok/n=0', r||' kept='||n);
  -- D03 positive: the client cancels as the app does (booking_screen.dart _cancelBooking) and the slot reopens
  r := pg_temp.run_as(C, format($q$update public.coaching_calls set status='cancelled' where id=%L and status='scheduled'$q$, c2));
  select count(*) into n from public.coach_availability where id='f2200000-0000-0000-0000-0000000005a2' and not is_booked;
  insert into res values ('D03 the client still cancels its call, and the slot reopens (positive control)', r='ok/n=1' and n=1, r||' reopened='||n);
  -- D04 positive: the coach's DELETE of its active client's call is unchanged
  r := pg_temp.run_as(C, format(book, c3, C, K, 'f2200000-0000-0000-0000-0000000005a3', 'f2200000-0000-0000-0000-0000000005a3'));
  r := r||' / '||pg_temp.run_as(K, format($q$delete from public.coaching_calls where id=%L$q$, c3));
  insert into res values ('D04 the coach''s delete of a call is unchanged (positive control)', r='ok/n=1 / ok/n=1', r);

  -- D05 a member deletes its COMPLETED workout session (its set logs would cascade)
  sid := 'f2200000-0000-0000-0000-00000000f501';
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,elapsed_seconds) values (%L,%L,'wk-d','D','in_progress',0)$q$, sid, M));
  r := r||' / '||pg_temp.run_as(M, format($q$insert into public.workout_set_logs(session_id,user_id,exercise_name,set_number,reps,weight_kg,set_id,completed) values (%L,%L,'Squat',1,5,100,'hd:s1',true)$q$, sid, M));
  r := r||' / '||pg_temp.run_as(M, format($q$update public.workout_sessions set status='completed', completed_at=now(), duration_seconds=1 where id=%L$q$, sid));
  r := r||' / '||pg_temp.run_as(M, format($q$delete from public.workout_sessions where id=%L$q$, sid));
  select count(*) into n from public.workout_sessions s join public.workout_set_logs l on l.session_id=s.id where s.id=sid and s.status='completed';
  insert into res values ('D05 a member cannot delete its completed workout session; its sets stay (R3-1)', n=1 and r like '%/ ok/n=0', r||' kept_with_sets='||n);
  -- D06 positive: an abandoned session is still deleted by its owner (the I-WRK-01 fixture cleanup)
  sid := 'f2200000-0000-0000-0000-00000000f502';
  r := pg_temp.run_as(M, format($q$insert into public.workout_sessions(id,user_id,workout_id,workout_title,status) values (%L,%L,'wk-ab','Ab','abandoned')$q$, sid, M));
  r := r||' / '||pg_temp.run_as(M, format($q$delete from public.workout_sessions where id=%L$q$, sid));
  insert into res values ('D06 a member still deletes an abandoned session (fixture cleanup, positive control)', r='ok/n=1 / ok/n=1', r);

  -- registrations at a free event (no capacity) as the app makes them, one later paid by the webhook
  insert into public.events(id,title,event_date,vendor_id,status,is_free,price) values (ev,'Run club',now()+interval '9 days',V,'published',true,0);
  r := pg_temp.run_as(M, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-HD-M','confirmed')$q$, ev, M));
  r := r||' / '||pg_temp.run_as(C, format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-HD-C','confirmed')$q$, ev, C));
  insert into public.payments(user_id,kind,event_id,amount_cents,currency,status) values (C,'event_ticket',ev,500,'usd','paid') returning id into pay;
  update public.event_registrations set paid=true, payment_id=pay where event_id=ev and user_id=C;   -- service path
  -- D07 the member deletes the registration it PAID for
  r := r||' / '||pg_temp.run_as(C, format($q$delete from public.event_registrations where event_id=%L and user_id=%L$q$, ev, C));
  select count(*) into n from public.event_registrations where event_id=ev and user_id=C and paid;
  insert into res values ('D07 a member cannot delete a registration it paid for (R3-1)', n=1 and r like '%/ ok/n=0', r||' kept='||n);
  -- D08 the host checks M in (vendor_service.dart setCheckedIn); M then deletes the attendance record
  r := pg_temp.run_as(V, format($q$update public.event_registrations set checked_in_at=now(), status='attended' where event_id=%L and user_id=%L$q$, ev, M));
  r := r||' / '||pg_temp.run_as(M, format($q$delete from public.event_registrations where event_id=%L and user_id=%L$q$, ev, M));
  select count(*) into n from public.event_registrations where event_id=ev and user_id=M and checked_in_at is not null;
  insert into res values ('D08 a member cannot delete a registration its host checked in (R3-1)', n=1 and r='ok/n=1 / ok/n=0', r||' kept='||n);
  -- D09 positive: an unpaid, unattended registration is still the member's to remove
  r := pg_temp.run_as('f2200000-0000-0000-0000-0000000000a2', format($q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,'TKT-HD-M2','confirmed')$q$, ev, 'f2200000-0000-0000-0000-0000000000a2'));
  r := r||' / '||pg_temp.run_as('f2200000-0000-0000-0000-0000000000a2', format($q$delete from public.event_registrations where event_id=%L$q$, ev));
  insert into res values ('D09 an unpaid, unattended registration can still be removed by its member (positive control)', r='ok/n=1 / ok/n=1', r);
  -- D10 positive: the host deletes its event; registrations (paid and attended ones too) cascade as before
  r := pg_temp.run_as(V, format($q$delete from public.events where id=%L$q$, ev));
  select count(*) into n from public.event_registrations where event_id=ev;
  insert into res values ('D10 a host''s event delete still cascades its registrations (RLS does not govern the FK action; positive control)', r='ok/n=1' and n=0, r||' left='||n);
end $$;

-- ============================================================================================
-- 221 · a relationship has two parties (R1-8)
-- ============================================================================================
do $$
declare
  K constant uuid := 'f2200000-0000-0000-0000-0000000000c1';
  M constant uuid := 'f2200000-0000-0000-0000-0000000000a1';
  r text; n int;
begin
  -- X01 the service path (which 113's policy does not govern, like every definer writer) inserts a self-row
  r := pg_temp.run_svc(format($q$insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values (%L,%L,'active','coach')$q$, K, K));
  select count(*) into n from public.coach_client_relationships where coach_id=K and client_id=K;
  insert into res values ('X01 no writer can create a relationship with itself (CHECK, 23514) (R1-8)', r like '23514%' and n=0, r||' self_rows='||n);
  -- X02 ... nor turn an existing one into a self-row
  insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values (K, M, 'pending', 'client');
  r := pg_temp.run_svc(format($q$update public.coach_client_relationships set client_id=%L where coach_id=%L and client_id=%L$q$, K, K, M));
  select count(*) into n from public.coach_client_relationships where coach_id=K and client_id=K;
  insert into res values ('X02 an UPDATE cannot make a relationship a self-row (R1-8)', r like '23514%' and n=0, r||' self_rows='||n);
  -- X03 positive: two parties insert as before
  r := pg_temp.run_svc(format($q$insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values (%L,%L,'pending','client')$q$, K, 'f2200000-0000-0000-0000-0000000000a3'));
  insert into res values ('X03 a relationship between two accounts inserts as before (positive control)', r='ok/n=1', r);
  delete from public.coach_client_relationships where coach_id=K and client_id in (M, 'f2200000-0000-0000-0000-0000000000a3');
end $$;

-- ============================================================================================
-- 222 · an event's capacity is the database's (R3-10)
-- ============================================================================================
do $$
declare
  M  constant uuid := 'f2200000-0000-0000-0000-0000000000a1';
  M2 constant uuid := 'f2200000-0000-0000-0000-0000000000a2';
  M3 constant uuid := 'f2200000-0000-0000-0000-0000000000a3';
  C  constant uuid := 'f2200000-0000-0000-0000-0000000000b1';
  V  constant uuid := 'f2200000-0000-0000-0000-0000000000e1';
  ev constant uuid := 'f2200000-0000-0000-0000-00000000ee02';
  un constant uuid := 'f2200000-0000-0000-0000-00000000ee03';
  reg constant text := $q$insert into public.event_registrations(event_id,user_id,qr_code,status) values (%L,%L,%L,'confirmed')$q$;
  r text; x text; n int; cur int; pay uuid;
begin
  insert into public.events(id,title,event_date,vendor_id,status,is_free,price,max_capacity) values
    (ev,'Small group',now()+interval '9 days',V,'published',true,0,2),
    (un,'Open day',now()+interval '9 days',V,'published',true,0,null);
  -- C01 positive: two members register as the app does; the counter follows
  r := pg_temp.run_as(M, format(reg, ev, M, 'TKT-C-M'));
  r := r||' / '||pg_temp.run_as(M2, format(reg, ev, M2, 'TKT-C-M2'));
  select current_registered into cur from public.events where id=ev;
  insert into res values ('C01 members register while seats are free; current_registered counts them (positive control)', r='ok/n=1 / ok/n=1' and cur=2, r||' current_registered='||cur);
  -- C02 a third member registers for the full event
  r := pg_temp.run_as(M3, format(reg, ev, M3, 'TKT-C-M3'));
  select count(*) into n from public.event_registrations where event_id=ev;
  insert into res values ('C02 a member cannot register for a full event (R3-10)', r like '42501%full%' and n=2, r||' rows='||n);
  -- C03 a cancellation frees the seat (and the counter), and the next member gets it
  r := pg_temp.run_as(M, format($q$update public.event_registrations set status='cancelled' where event_id=%L and user_id=%L$q$, ev, M));
  select current_registered into cur from public.events where id=ev;
  r := r||' cur='||cur||' / '||pg_temp.run_as(M3, format(reg, ev, M3, 'TKT-C-M3'));
  insert into res values ('C03 a cancelled registration frees its seat for the next member (positive control)', r='ok/n=1 cur=1 / ok/n=1', r);
  -- C04 the member who cancelled takes its seat back while the event is full
  r := pg_temp.run_as(M, format($q$update public.event_registrations set status='confirmed' where event_id=%L and user_id=%L$q$, ev, M));
  select status into x from public.event_registrations where event_id=ev and user_id=M;
  insert into res values ('C04 a cancelled registration cannot be re-confirmed into a full event (R3-10)', r like '42501%' and x='cancelled', r||' status='||x);
  -- C06 the webhook's paid grant (service path) is not refused even when full: the money is taken (owner: NEW-EVENT-FULL)
  insert into public.payments(user_id,kind,event_id,amount_cents,currency,status) values (C,'event_ticket',ev,500,'usd','paid') returning id into pay;
  r := pg_temp.run_svc(format($q$insert into public.event_registrations(event_id,user_id,status,paid,payment_id) values (%L,%L,'registered',true,%L) on conflict (event_id,user_id) do nothing$q$, ev, C, pay));
  select current_registered into cur from public.events where id=ev;
  insert into res values ('C06 a paid grant on the service path still lands at a full event and is counted (owner gate NEW-EVENT-FULL)', r='ok/n=1' and cur=3, r||' current_registered='||cur);
  -- C05 positive: the host checks a member in at the full -- now OVERBOOKED -- event (a held seat is kept, never recounted)
  r := pg_temp.run_as(V, format($q$update public.event_registrations set checked_in_at=now(), status='attended' where event_id=%L and user_id=%L$q$, ev, M2));
  insert into res values ('C05 the host still checks in at a full, even overbooked, event (positive control)', r='ok/n=1', r);
  -- C07 positive: no max_capacity means no limit
  r := pg_temp.run_as(M, format(reg, un, M, 'TKT-U-M'))||' / '||pg_temp.run_as(M2, format(reg, un, M2, 'TKT-U-M2'))||' / '||pg_temp.run_as(M3, format(reg, un, M3, 'TKT-U-M3'));
  select current_registered into cur from public.events where id=un;
  insert into res values ('C07 an event with no max_capacity takes every registration (positive control)', r='ok/n=1 / ok/n=1 / ok/n=1' and cur=3, r||' current_registered='||cur);
  -- C08 a member removes its unpaid registration: the counter follows
  r := pg_temp.run_as(M3, format($q$delete from public.event_registrations where event_id=%L and user_id=%L$q$, un, M3));
  select current_registered into cur from public.events where id=un;
  insert into res values ('C08 removing a registration lowers current_registered (positive control)', r='ok/n=1' and cur=2, r||' current_registered='||cur);
  -- C09 event_seats_left: service role reads it (0 when full, NULL when unlimited); members cannot call it
  if to_regprocedure('public.event_seats_left(uuid)') is null then
    insert into res values ('C09 event_seats_left answers the service role (full=0, unlimited=NULL) and not members', false, 'missing');
  else
    set local role service_role;
    execute format('select coalesce(public.event_seats_left(%L)::text,''NULL'')||''/''||coalesce(public.event_seats_left(%L)::text,''NULL'')', ev, un) into x;
    reset role;
    insert into res values ('C09 event_seats_left answers the service role (full=0, unlimited=NULL) and not members',
      x='0/NULL' and not has_function_privilege('authenticated','public.event_seats_left(uuid)','EXECUTE')
        and not has_function_privilege('anon','public.event_seats_left(uuid)','EXECUTE'),
      'seats='||x||' authenticated='||has_function_privilege('authenticated','public.event_seats_left(uuid)','EXECUTE'));
  end if;
end $$;

-- ============================================================================================
-- 223 · a conversation's preview is the last message sent (R3-17)
-- ============================================================================================
do $$
declare
  K  constant uuid := 'f2200000-0000-0000-0000-0000000000c1';
  C  constant uuid := 'f2200000-0000-0000-0000-0000000000b1';
  M  constant uuid := 'f2200000-0000-0000-0000-0000000000a1';
  M2 constant uuid := 'f2200000-0000-0000-0000-0000000000a2';
  r text; x text; conv uuid; conv2 uuid := 'f2200000-0000-0000-0000-00000000cc02'; t0 timestamptz;
begin
  -- V01 positive: the app opens the conversation (messaging_service.dart -> get_or_create_conversation)
  perform set_config('request.jwt.claims', json_build_object('sub',C,'role','authenticated')::text, true);
  set local role authenticated;
  conv := public.get_or_create_conversation(K);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  insert into res values ('V01 a conversation opens through get_or_create_conversation (positive control)', conv is not null, coalesce(conv::text,'none'));
  -- V02 the coach sends a message as the app does; the preview is that message, at the server's time
  r := pg_temp.run_as(K, format($q$insert into public.messages(conversation_id,sender_id,content,is_read,sent_at) values (%L,%L,'See you Tuesday',false,now())$q$, conv, K));
  select last_message into x from public.conversations where id=conv;
  insert into res values ('V02 a sent message becomes the conversation preview (R3-17)', r='ok/n=1' and x='See you Tuesday', r||' preview='||coalesce(x,'none'));
  -- V03 the client rewrites the preview with no message behind it (and dates it into the future)
  r := pg_temp.run_as(C, format($q$update public.conversations set last_message='Your coach: payment failed, re-enter your card at evil.example', last_message_at=now()+interval '30 days' where id=%L$q$, conv));
  select last_message, last_message_at into x, t0 from public.conversations where id=conv;
  insert into res values ('V03 a participant cannot write a preview no message says (R3-17)', x='See you Tuesday' and t0 <= now(), r||' preview='||coalesce(x,'none'));
  -- V04 positive: the app's own post-send UPDATE (messaging_service.dart sendMessage) still answers one row,
  -- so it reports nothing -- it just no longer decides the preview
  r := pg_temp.run_as(C, format($q$insert into public.messages(conversation_id,sender_id,content,is_read,sent_at) values (%L,%L,'Thanks!',false,now())$q$, conv, C));
  r := r||' / '||pg_temp.run_as(C, format($q$update public.conversations set last_message='Thanks!', last_message_at=now()+interval '1 day' where id=%L$q$, conv));
  select last_message, last_message_at into x, t0 from public.conversations where id=conv;
  insert into res values ('V04 the app''s existing preview update is harmless: 1 row, preview = the message, server time (positive control)', r='ok/n=1 / ok/n=1' and x='Thanks!' and t0 <= now(), r||' preview='||x);
  -- V05 a member creates a conversation directly (policy "participants can insert conversations") with a forged preview
  r := pg_temp.run_as(M, format($q$insert into public.conversations(id,participant_1,participant_2,last_message,last_message_at) values (%L,%L,%L,'Forged preview',now()+interval '30 days')$q$, conv2, M, M2));
  select coalesce(last_message,'NULL') into x from public.conversations where id=conv2;
  insert into res values ('V05 a new conversation starts with no preview, whatever the insert says (R3-17)', r='ok/n=1' and x='NULL', r||' preview='||x);
  -- V06 positive: the service path may still write a preview (support, repairs)
  r := pg_temp.run_svc(format($q$update public.conversations set last_message='(service)' where id=%L$q$, conv));
  select last_message into x from public.conversations where id=conv;
  insert into res values ('V06 the service path is unchanged (positive control)', r='ok/n=1' and x='(service)', r||' preview='||x);
end $$;

select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
