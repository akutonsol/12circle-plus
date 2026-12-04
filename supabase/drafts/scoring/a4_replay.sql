-- PROV-SCORING-A v4 (draft) rows. Run on 000-240 + PROV_SCORING_A_v4_award_action.sql. ROLLED BACK.
-- Output PASS|id|detail / FAIL|id|detail. Parameter rows set score_policy / score_rules inside the
-- transaction (as the owner would on the service path) and put the placeholder back.
\ir _helpers.sql
do $$
declare
  M  constant uuid := 'a4000000-0000-0000-0000-0000000000a1';
  K  constant uuid := 'a4000000-0000-0000-0000-0000000000c1';
  K2 constant uuid := 'a4000000-0000-0000-0000-0000000000c2';
  AD constant uuid := 'a4000000-0000-0000-0000-0000000000ad';
  r text; r2 text; r3 text; l0 int; x text;
  slot1 uuid := gen_random_uuid(); slot2 uuid := gen_random_uuid();
  c_book uuid := gen_random_uuid(); c_canc uuid := gen_random_uuid(); c_done uuid := gen_random_uuid(); c_k2 uuid := gen_random_uuid();
  meal1 uuid := gen_random_uuid(); meal2 uuid := gen_random_uuid(); meal3 uuid := gen_random_uuid();
  ai_k uuid := gen_random_uuid(); ai_self uuid := gen_random_uuid();
  ch_ad uuid := gen_random_uuid(); ch_k2 uuid := gen_random_uuid();
begin
  insert into public.workout_sessions(user_id,workout_id,workout_title,status,started_at) values (M,'wk-x','Legs','completed',now()-interval '1 hour');
  insert into public.coach_availability(id,coach_id,slot_time) values (slot1,K,now()+interval '2 days'),(slot2,K,now()+interval '3 days');
  insert into public.coaching_calls(id,client_id,coach_id,availability_slot_id,scheduled_at,status) values
    (c_book,M,K,slot1,now()+interval '2 days','scheduled'), (c_canc,M,K,slot2,now()+interval '3 days','scheduled'),
    (c_done,M,K,null,now()-interval '1 day','scheduled'), (c_k2,M,K2,null,now()-interval '1 day','scheduled');
  update public.coaching_calls set status='cancelled' where id=c_canc;
  update public.coaching_calls set status='completed' where id in (c_done, c_k2);
  insert into public.nutrition_logs(id,user_id,food_name) values (meal1,M,'a'),(meal2,M,'b'),(meal3,M,'c');
  insert into public.action_items(id,client_id,coach_id,title,status,created_by) values
    (ai_k,M,K,'Walk','completed','coach'), (ai_self,M,null,'Self','completed','client');
  insert into public.challenges(id,coach_id,title,type,target_value,status) values
    (ch_ad,AD,'Admin','workout',5,'active'), (ch_k2,K2,'K2','workout',5,'active');
  insert into public.challenge_participants(challenge_id,user_id,current_progress) values (ch_ad,M,0),(ch_k2,M,0);

  -- the contract
  select string_agg(pg_get_function_identity_arguments(p.oid), ';') into x from pg_proc p where p.proname='award_action';
  insert into res values ('AV01 award_action takes only the action and its reference (no points, key, category, day)', x = 'p_action text, p_ref text', x);
  r := pg_temp.run_anon($q$select public.award_action('protein_goal')::text$q$);
  insert into res values ('AV02 anon cannot call award_action', r like '42501%', r);
  l0 := pg_temp.life(M);
  r := pg_temp.act(M,'protein_goal'); r2 := pg_temp.act(M,'protein_goal'); r3 := pg_temp.act(M,'made_up');
  select dedup_key into x from public.score_events where user_id=M and action='protein_goal';
  insert into res values ('AV03 a self-reported award pays the rule''s points once per server day under the app''s key', r='ok:15' and r2='ok:0' and r3 like '22023%' and x = 'protein:'||to_char((now() at time zone 'UTC')::date,'YYYY-MM-DD'), r||' / '||r2||' / '||r3||' key='||x);
  r := pg_temp.act(M,'workout_complete','wk-x'); r2 := pg_temp.act(M,'workout_complete','wk-none');
  insert into res values ('AV04 workout_complete: own completed session +25; none 42501 (237 evidence)', r='ok:25' and r2 like '42501%', r||' / '||r2);
  r := pg_temp.act(M,'book_session',c_book::text); r2 := pg_temp.act(M,'book_session',c_canc::text);
  select dedup_key into x from public.score_events where user_id=M and action='book_session';
  insert into res values ('AV05 book_session by call id pays under the slot key the app always used; a cancelled call refused', r='ok:15' and r2 like '42501%' and x='book:'||slot1, r||' / '||r2||' key='||x);
  r := pg_temp.act(M,'attend_session',c_canc::text); r2 := pg_temp.act(M,'attend_session',c_done::text);
  insert into res values ('AV06 attend_session: a cancelled call never pays (REVIEW_3 D5); a coach-completed call +25', r like '42501%' and r2='ok:25', r||' / '||r2);
  r := pg_temp.act(M,'meal_log',meal1::text); r2 := pg_temp.act(M,'meal_log','1764790000000001');
  insert into res values ('AV07 meal_log names the meal row; a timestamp is refused on the new contract', r='ok:5' and r2 like '22023%', r||' / '||r2);
  r := pg_temp.act(M,'review_feedback','anything');
  select coalesce(ref_id,'NULL') into x from public.score_events where user_id=M and action='review_feedback';
  insert into res values ('AV08 a self-reported award ignores and does not store a reference', r='ok:5' and x='NULL', r||' ref_id='||x);

  -- PARAMETERS (owner): each set, measured, and put back to its placeholder
  update public.score_rules set daily_cap = 2 where action='meal_log';
  r := pg_temp.act(M,'meal_log',meal2::text); r2 := pg_temp.act(M,'meal_log',meal3::text);
  insert into res values ('AV09 per-action daily cap (R-RM3-01 b) when set: the third meal today pays 0', r='ok:5' and r2='ok:0', r||' / '||r2);
  update public.score_rules set daily_cap = null where action='meal_log';
  update public.score_policy set member_daily_ceiling = (select coalesce(sum(points),0)::int + 12 from public.score_events where user_id=M and points>0 and created_at >= (now() at time zone 'UTC')::date::timestamp at time zone 'UTC');
  r := pg_temp.act(M,'water_goal'); r2 := pg_temp.act(M,'message_coach');
  insert into res values ('AV10 per-member daily ceiling (R-RM3-01 b) when set (today''s total + 12): +10 fits, the next +5 pays 0', r='ok:10' and r2='ok:0', r||' / '||r2);
  update public.score_policy set member_daily_ceiling = null;
  update public.score_policy set day_clock='member_tz'; update public.user_profiles set time_zone='Pacific/Kiritimati' where id=M;
  r := pg_temp.act(M,'nutrition_day');
  select dedup_key into x from public.score_events where user_id=M and action='nutrition_day';
  insert into res values ('AV11 day_clock member_tz (R-RM3-01 c): the key is the member''s own day (UTC+14 here)', r='ok:20' and x='nutrition_day:'||to_char((now() at time zone 'Pacific/Kiritimati')::date,'YYYY-MM-DD'), r||' key='||coalesce(x,'none'));
  update public.score_policy set day_clock='utc';
  update public.score_policy set dead_actions_payable=false;
  r := pg_temp.act(M,'habit_streak_7'); r2 := pg_temp.act(M,'community_post');
  insert into res values ('AV12 dead actions off (R-RM3-01 d): an action no app path sends is not payable; live ones are', r like '22023%' and r2='ok:5', r||' / '||r2);
  update public.score_policy set dead_actions_payable=true;
  l0 := pg_temp.life(M);
  update public.score_policy set idle_penalty_enabled=false;
  r := pg_temp.run_as(M, $q$select public.penalize_action('idle_penalty')::text$q$);
  update public.score_policy set idle_penalty_enabled=true;
  r2 := pg_temp.run_as(M, $q$select public.penalize_action('idle_penalty')::text$q$);
  insert into res values ('AV13 idle penalty (R-RM3-01 e): off pays nothing, on takes the rule''s 5', r='ok:0' and r2='ok:5' and l0 - pg_temp.life(M) = 5, r||' / '||r2);
  -- SYBIL (OD-40)
  r := pg_temp.act(M,'action_item_complete',ai_self::text);
  insert into res values ('AV14 sybil none (today): a member-created action item still pays (E3, owner)', r='ok:10', r);
  update public.score_policy set sybil_mode='approved_coach';
  r  := pg_temp.act(M,'attend_session',c_k2::text);
  r2 := pg_temp.act(M,'challenge_join',ch_ad::text);
  r3 := pg_temp.act(M,'action_item_complete',ai_k::text);
  insert into res values ('AV15 sybil approved_coach: an unapproved coach''s evidence does not count (no coach_eligibility here); an admin''s does', r like '42501%' and r2='ok:25' and r3 like '42501%', r||' / '||r2||' / '||r3);
  update public.score_policy set sybil_mode='paid_relationship';
  insert into public.subscriptions(user_id,kind,coach_id,status) values (M,'coaching',K,'active');
  r  := pg_temp.act(M,'action_item_complete',ai_k::text);
  r2 := pg_temp.act(M,'attend_session',c_k2::text);
  r3 := pg_temp.act(M,'challenge_join',ch_k2::text);
  insert into res values ('AV16 sybil paid_relationship: a coach the member pays counts; an unpaid coach''s call/challenge does not', r='ok:10' and r2 like '42501%' and r3 like '42501%', r||' / '||r2||' / '||r3);
  update public.score_policy set sybil_mode='none';
  -- min-build gate reaches the new contract too
  update public.app_release_policy set enforced=true, min_supported_build=9;
  r := pg_temp.run_as(M, $q$select public.award_action('habits_all')::text$q$, '{"x-app-build":"8"}');
  update public.app_release_policy set enforced=false, min_supported_build=null;
  insert into res values ('AV17 the 236 gate applies to award_action (old build refused PT426 when the owner enforces)', r like 'PT426%', r);
end $$;
select (case when ok then 'PASS' else 'FAIL' end)||'|'||id||'|'||coalesce(detail,'') from res order by id;
rollback;
