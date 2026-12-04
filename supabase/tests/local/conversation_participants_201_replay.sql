-- Migration 201 regression: a participant cannot re-point a conversation.
-- LOCAL REPLAY only (loopback scratch DB). One transaction, always ROLLED BACK.
-- Writes and reads issued as `authenticated` with JWT claims. Every refusal has a
-- positive control, and every refusal is checked by the row's state, not only
-- by the error (an RLS-filtered UPDATE changes 0 rows without an error).
-- Output: `PASS|id|detail` or `FAIL|id|detail` per assertion.

\set ON_ERROR_STOP off
begin;
create temp table res(id text, ok boolean, detail text);
grant all on res to authenticated;

create function pg_temp.run_as(u uuid, stmt text) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin execute stmt; r := 'ok'; exception when others then r := sqlstate || ':' || sqlerrm; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

-- A refusal counts only if it is 201's own (42501 with its message), so a row-level
-- security refusal of the same SQLSTATE cannot pass for it.
create function pg_temp.locked(r text) returns boolean language sql as $$
  select r like '42501:%participants cannot be changed%' $$;

create function pg_temp.sees(u uuid, q text) returns int language plpgsql as $$
declare n int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  execute 'select count(*) from ' || q into n;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return n;
end $$;

create function pg_temp.rpc_as(u uuid, other uuid) returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated;
  begin r := public.get_or_create_conversation(other)::text; exception when others then r := 'ERR:'||sqlstate; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return r;
end $$;

-- Each assertion starts from the same row: A<->B, preview 'hello'. The reset runs
-- on the service path (no JWT), which 201 leaves unrestricted (K10 proves it).
create function pg_temp.reset() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', '', true);
  update public.conversations set participant_1='a2010000-0000-0000-0000-0000000201a1',
    participant_2='b2010000-0000-0000-0000-0000000201b1', last_message='hello'
   where id='e2010000-0000-0000-0000-0000000201ab';
  delete from public.conversations where id<>'e2010000-0000-0000-0000-0000000201ab'
    and (participant_1::text like 'a2010000%' or participant_2::text like 'a2010000%');
end $$;

-- A and B share a conversation (AB) with one message from B. C is a third user
-- who shares nothing with A. D is a fourth user (not a participant of AB).
insert into auth.users(id,email) values
  ('a2010000-0000-0000-0000-0000000201a1','cv-a@local'),
  ('b2010000-0000-0000-0000-0000000201b1','cv-b@local'),
  ('c2010000-0000-0000-0000-0000000201c1','cv-c@local'),
  ('d2010000-0000-0000-0000-0000000201d1','cv-d@local')
on conflict (id) do nothing;
insert into public.conversations(id,participant_1,participant_2,last_message,last_message_at) values
  ('e2010000-0000-0000-0000-0000000201ab','a2010000-0000-0000-0000-0000000201a1','b2010000-0000-0000-0000-0000000201b1','hello', now());
insert into public.messages(id,conversation_id,sender_id,content) values
  ('f2010000-0000-0000-0000-0000000201f1','e2010000-0000-0000-0000-0000000201ab','b2010000-0000-0000-0000-0000000201b1','private to A and B');

do $$
declare
  A constant uuid := 'a2010000-0000-0000-0000-0000000201a1';
  B constant uuid := 'b2010000-0000-0000-0000-0000000201b1';
  C constant uuid := 'c2010000-0000-0000-0000-0000000201c1';
  D constant uuid := 'd2010000-0000-0000-0000-0000000201d1';
  AB constant uuid := 'e2010000-0000-0000-0000-0000000201ab';
  r text; p1 uuid; p2 uuid; n int; lm text; v text; cd text;
  -- Phase 5 integration (re-pin, disclosed): from 223 the preview is the server's (R3-17). A
  -- participant's UPDATE is still accepted (201's purpose: it is not refused) but last_message keeps
  -- the stored value. lm0 = the value before the write; srv = 223 is present on this build.
  lm0 text; srv boolean := to_regproc('public.conversations_preview_server_owned') is not null;
begin
  -- R1: participant_1 re-points the other slot to C.
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('update public.conversations set participant_2=%L where id=%L', C, AB));
  select participant_1, participant_2 into p1, p2 from public.conversations where id=AB;
  insert into res values ('R1 participant_1 cannot re-point participant_2 to a third user', pg_temp.locked(r) and p1=A and p2=B,
    'sqlstate='||r||' p2_is_B='||(p2=B));
  -- R2: participant_2 re-points the other slot to C.
  perform pg_temp.reset();
  r := pg_temp.run_as(B, format('update public.conversations set participant_1=%L where id=%L', C, AB));
  select participant_1, participant_2 into p1, p2 from public.conversations where id=AB;
  insert into res values ('R2 participant_2 cannot re-point participant_1 to a third user', pg_temp.locked(r) and p1=A and p2=B,
    'sqlstate='||r||' p1_is_A='||(p1=A));
  -- R3: a participant replaces itself (hands its seat to C).
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('update public.conversations set participant_1=%L where id=%L', C, AB));
  select participant_1, participant_2 into p1, p2 from public.conversations where id=AB;
  insert into res values ('R3 a participant cannot hand its own seat to a third user', pg_temp.locked(r) and p1=A and p2=B,
    'sqlstate='||r||' unchanged='||(p1=A and p2=B));
  -- R4: swapping the two slots is also a change of participants.
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('update public.conversations set participant_1=%L, participant_2=%L where id=%L', B, A, AB));
  select participant_1, participant_2 into p1, p2 from public.conversations where id=AB;
  insert into res values ('R4 swapping the two slots is refused', pg_temp.locked(r) and p1=A and p2=B,
    'sqlstate='||r||' unchanged='||(p1=A and p2=B));
  -- R5: re-point mixed with a legitimate preview change: nothing is written.
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('update public.conversations set participant_2=%L, last_message=%L where id=%L', C, 'smuggled', AB));
  select participant_2, last_message into p2, lm from public.conversations where id=AB;
  insert into res values ('R5 a re-point bundled with a preview update writes nothing', pg_temp.locked(r) and p2=B and lm='hello',
    'sqlstate='||r||' last_message='||lm);
  -- R8: the upsert route (PostgREST resolution=merge-duplicates → ON CONFLICT DO UPDATE).
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('insert into public.conversations(id,participant_1,participant_2) values (%L,%L,%L) on conflict (id) do update set participant_1=excluded.participant_1, participant_2=excluded.participant_2', AB, A, C));
  select participant_1, participant_2 into p1, p2 from public.conversations where id=AB;
  insert into res values ('R8 an upsert cannot re-point the conversation', pg_temp.locked(r) and p1=A and p2=B,
    'result='||left(r,60)||' p2_is_B='||(p2=B));
  -- R6: after a re-point attempt, C still cannot read A<->B.
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('update public.conversations set participant_2=%L where id=%L', C, AB));
  n := pg_temp.sees(C, format('public.messages where conversation_id=%L', AB));
  insert into res values ('R6 the third user still reads none of the thread', n=0, 'C_sees='||n);
  n := pg_temp.sees(C, format('public.conversations where id=%L', AB));
  insert into res values ('R7 …nor the conversation row', n=0, 'C_sees_row='||n);

  -- Positive controls: every valid workflow still works.
  perform pg_temp.reset();
  select last_message into lm0 from public.conversations where id=AB;
  r := pg_temp.run_as(A, format('update public.conversations set last_message=%L, last_message_at=now() where id=%L', 'from A', AB));
  select last_message into lm from public.conversations where id=AB;
  insert into res values ('K1 participant_1 updates the preview (the app''s write); from 223 accepted but the preview stays the server''s', r='ok' and (case when srv then lm is not distinct from lm0 else lm='from A' end), 'sqlstate='||r||' last_message='||coalesce(lm,'NULL')||' srv='||srv);
  perform pg_temp.reset();
  select last_message into lm0 from public.conversations where id=AB;
  r := pg_temp.run_as(B, format('update public.conversations set last_message=%L, last_message_at=now() where id=%L', 'from B', AB));
  select last_message into lm from public.conversations where id=AB;
  insert into res values ('K2 participant_2 updates the preview; from 223 accepted but the preview stays the server''s', r='ok' and (case when srv then lm is not distinct from lm0 else lm='from B' end), 'sqlstate='||r||' last_message='||coalesce(lm,'NULL')||' srv='||srv);
  perform pg_temp.reset();
  select last_message into lm0 from public.conversations where id=AB;
  r := pg_temp.run_as(A, format('update public.conversations set participant_1=%L, last_message=%L where id=%L', A, 'same seat', AB));
  select last_message into lm from public.conversations where id=AB;
  insert into res values ('K3 naming the unchanged participant in an update is allowed', r='ok' and (case when srv then lm is not distinct from lm0 else lm='same seat' end), 'sqlstate='||r||' last_message='||coalesce(lm,'NULL')||' srv='||srv);
  perform pg_temp.reset();
  v := pg_temp.rpc_as(A, B);
  insert into res values ('K4 get_or_create_conversation returns the existing A<->B row', v=AB::text, 'returned='||v);
  perform pg_temp.reset();
  v := pg_temp.rpc_as(A, D);
  select count(*) into n from public.conversations where least(participant_1,participant_2)=least(A,D) and greatest(participant_1,participant_2)=greatest(A,D);
  insert into res values ('K5 get_or_create_conversation still creates a new pair', v not like 'ERR:%' and n=1, 'returned='||v||' rows='||n);
  perform pg_temp.reset();
  r := pg_temp.run_as(A, format('insert into public.messages(conversation_id,sender_id,content) values (%L,%L,%L)', AB, A, 'reply'));
  insert into res values ('K6 a participant still sends a message', r='ok', 'sqlstate='||r);
  r := pg_temp.run_as(A, format('update public.messages set is_read=true where conversation_id=%L and sender_id<>%L', AB, A));
  select is_read::text into cd from public.messages where id='f2010000-0000-0000-0000-0000000201f1';
  insert into res values ('K7 the recipient still marks messages read', r='ok' and cd='true', 'sqlstate='||r||' is_read='||cd);
  n := pg_temp.sees(B, format('public.messages where conversation_id=%L', AB));
  insert into res values ('K8 both participants still read the thread', n=2 and pg_temp.sees(A, format('public.messages where conversation_id=%L', AB))=2, 'B_sees='||n);
  n := pg_temp.sees(D, format('public.conversations where id=%L', AB));
  insert into res values ('K9 a non-participant reads no conversation row (unchanged)', n=0, 'D_sees_row='||n);
  -- K10: the service path (no auth.uid()) can still repair participants.
  perform pg_temp.reset();
  begin
    set local role service_role;
    update public.conversations set participant_2=C where id=AB;
    select participant_2 into p2 from public.conversations where id=AB;
    r := case when p2=C then 'ok' else 'unchanged' end;
    update public.conversations set participant_2=B where id=AB;
    reset role;
  exception when others then r := sqlstate; reset role; end;
  insert into res values ('K10 the service path (service_role, no signed-in user) can still change participants', r='ok', 'result='||r);
end $$;

select case when ok then 'PASS' else 'FAIL' end || '|' || id || '|' || detail from res order by id;
rollback;
