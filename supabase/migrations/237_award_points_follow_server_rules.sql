-- Migration 237. award_points / penalize_points pay the server's points for the action, under the
-- action's own key, and only for the caller's own evidence in the state the action needs.
-- (Phase 5 scoring workstream. Closes the decision-free part of REVIEW_3 D1 (P0: client-chosen points),
--  D5 (attend_session paid for cancelled calls), S-04 (event_attend / attend_session accepted any
--  status), S-06 (challenge_complete checked participation only), and P4 G01/G13/V01/V02/X03.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["237"].
-- Depends on: 035 (award_points, score tables), 054 + 216 (penalize_points), 205 (event check-in is
--   the host's), 206 + 211 (coaching calls: parties fixed, client books slots, coach completes),
--   207 + 215 (workout session lifecycle is the server's), 217 (client action items), 236 (the
--   minimum-app-build gate, called first; OFF by default).
--
-- THE DEFECT (supabase/tests/local/scoring_integrity_235_240_replay.sql, rows A01-A11, W01-W05, N01-N03,
--   HB1-HB2, C01, E01-E02, G01-G03, I01, B01-B04, P01-P03; every refusal row FAILs on 000-219):
--   award_points(p_category, p_action, p_points, p_ref_type, p_ref_id, p_dedup_key) is granted to
--   every signed-in member and trusts all six arguments: the points (1,000,000 in one call), the
--   action (any text), the key (a fresh key replays any award), and the reference (never checked).
--   Badges are auto-granted from the total and user_badges is readable by every account.
--
-- THE FIX -- the SAME client contract (no app change; every shipped build keeps working):
--   * public.score_rules: one row per action the app has ever sent (score_engine.dart, unchanged
--     since the initial commit): category, points, ref_type, the app's own key template and the
--     evidence the action names. The VALUES ARE THE APP'S (R-RM3-01 is still the owner's): this
--     migration decides nothing about how much an action is worth, it only stops the CLIENT deciding.
--   * award_points: unknown action -> 22023. Points and category come from the rule (p_points must
--     still be positive, as before, and is otherwise ignored). The key must be the action's own
--     key: the template with the verified reference and, for a daily/weekly key, a day the device
--     can be on (UTC-1 .. UTC+1: the app writes the DEVICE's date) -> else 22023. A referenced
--     action needs the caller's own row in the state the action needs -> else 42501:
--       workout_start          a session of that workout opened after its last start award
--       workout_complete/_resume_finish   a COMPLETED session of that workout (207: server-owned)
--       meal_log               the caller's nutrition_logs row. Builds before E4 send a timestamp:
--                              the award binds to the member's newest meal that has not paid, and
--                              is stored under that meal's key -- one award per meal, never more
--       habit_complete         the caller's habit, logged done (habit_logs) on the key's day
--       checkin_weekly         the caller's check-in for the device's current week
--       event_attend           the caller's registration, checked in by the host (205), not cancelled
--       challenge_join         the caller's participation
--       challenge_complete     the caller's participation at the challenge's target (S-06)
--       action_item_complete   the caller's action item, status completed
--       book_session           the caller's non-cancelled call ON A SLOT (by call id, or by slot id
--                              for builds before E4); the key is the slot's, as the app writes it
--       attend_session         the caller's call, completed by the coach (206) -- never a cancelled
--                              or not-yet-held call (D5)
--     The stored ref_id is the verified reference (NULL for a self-reported action: V02); ref_type is
--     the rule's.
--   * One award at a time per member (transaction advisory lock), INSERT ... ON CONFLICT DO NOTHING,
--     and totals/badges change only when an event was inserted: concurrent duplicates pay once and
--     never error (035's EXISTS pre-check raised 23505 to the loser).
--   * penalize_points: only a penalty action in the rules (idle_penalty), of the rule's size; the
--     caller's dedup key is ignored (it could occupy an award's key: P03). 216's month logic kept.
--
-- WHAT THIS DOES NOT CLOSE (owner decisions, OD-22 / OD-40 / OD-21; see the Phase 5 scoring report):
--   self-created evidence (a fresh free-text workout id per session, self-made habits/meals/action
--   items, challenges any member can create), self-reported actions (protein/water/nutrition day/
--   habits all/streak/photos/post/message/review/week bonus: once per device day or week, unverified),
--   caps, the member's clock/time zone, dead actions (still payable once their evidence exists), the
--   idle penalty's future, sybil coach/vendor accounts, historical points. PROV-SCORING-A v4 (server-
--   computed award_action) and B (revoke these two from clients) remain drafts.
--
-- Behaviour change for legitimate use, stated: an award whose evidence is missing is now refused
--   (42501) instead of paid; the app reports and swallows award errors (ScoreEngine._award, Rule O),
--   so no user flow breaks. The rare path where the app awards workout_complete without a completed
--   session (active_workout_screen.dart: no session id) no longer pays.
-- Rollback: re-run 035's award_points and 216's penalize_points (CREATE OR REPLACE keeps the ACL), then
--   DROP TABLE public.score_rules.

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (integration review IR-6): this file redefines a function migration 216
  -- (pending) defines or changes; applied before 216 it would restate rules on the wrong base.
  IF NOT (EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = 'penalize_points' AND p.prosrc LIKE '%current_cycle_score = coalesce(v_cycle, 0)%')) THEN
    RAISE EXCEPTION 'migration 237 requires migration 216 (penalize_points with 216''s month cycle) to be applied first';
  END IF;
END
$order$;

DO $dep_c3$
BEGIN
  -- Phase 6 WP3-C3 dependency guard: 237's evidence checks (event_checked_in, call_completed, session_completed) read
  -- columns that are server-owned only after 205/206/207; without them a member forges the evidence and is paid.
  IF NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = 'enforce_registration_integrity' AND p.prosrc LIKE '%205: attendance%')
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.coaching_calls') AND tgname = 'trg_coaching_calls_parties' AND NOT tgisinternal)
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.workout_sessions') AND tgname = 'trg_workout_sessions_server_lifecycle' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'migration 237 requires migrations 205, 206, 207 to be applied first';
  END IF;
END
$dep_c3$;

CREATE TABLE IF NOT EXISTS public.score_rules (
  action       text PRIMARY KEY,
  category     text    NOT NULL,
  points       integer NOT NULL CONSTRAINT score_rules_points_positive CHECK (points > 0),
  ref_type     text,
  evidence     text,
  key_template text,
  is_penalty   boolean NOT NULL DEFAULT false,
  CONSTRAINT score_rules_award_has_key CHECK (is_penalty OR key_template IS NOT NULL),
  CONSTRAINT score_rules_evidence_names_ref CHECK ((evidence IS NULL) = (ref_type IS NULL))
);
ALTER TABLE public.score_rules ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.score_rules FROM PUBLIC, anon, authenticated;
-- re-review RR-5: an earlier candidate's blanket read policy is removed if present.
DROP POLICY IF EXISTS "members read the scoring rules" ON public.score_rules;
-- No member grant and no member policy (Phase 5 integration, guard SEC-027 "no blanket read policy"):
-- only award_points / penalize_points read the rules, as SECURITY DEFINER; no app or Edge Function
-- reads this table. RLS stays on with no policy, so a direct member read is refused.

-- Verbatim from apps/mobile/lib/features/scoring/data/score_engine.dart (category, action, points,
-- refType, dedupKey). {day} = the device's YYYY-MM-DD; {week} = the device's Monday, Y-M-D unpadded.
INSERT INTO public.score_rules (action, category, points, ref_type, evidence, key_template, is_penalty) VALUES
 ('workout_start',         'workouts',   5,   'workout',     'session_opened',        'workout_start:{ref}:{day}', false),
 ('workout_complete',      'workouts',   25,  'workout',     'session_completed',     'workout_complete:{ref}',    false),
 ('workout_resume_finish', 'workouts',   15,  'workout',     'session_completed',     'workout_resume:{ref}',      false),
 ('workout_week_bonus',    'workouts',   50,  NULL,          NULL,                    'workout_week:{week}',       false),
 ('meal_log',              'nutrition',  5,   'meal',        'own_meal',              'meal:{ref}',                false),
 ('protein_goal',          'nutrition',  15,  NULL,          NULL,                    'protein:{day}',             false),
 ('water_goal',            'nutrition',  10,  NULL,          NULL,                    'water:{day}',               false),
 ('nutrition_day',         'nutrition',  20,  NULL,          NULL,                    'nutrition_day:{day}',       false),
 ('habit_complete',        'habits',     5,   'habit',       'habit_done_on_day',     'habit:{ref}:{day}',         false),
 ('habits_all',            'habits',     20,  NULL,          NULL,                    'habits_all:{day}',          false),
 ('habit_streak_7',        'habits',     50,  NULL,          NULL,                    'habit_streak7:{day}',       false),
 ('checkin_weekly',        'checkins',   25,  'checkin',     'checkin_this_week',     'checkin:{ref}',             false),
 ('photos_upload',         'checkins',   20,  NULL,          NULL,                    'photos:{day}',              false),
 ('assessment',            'checkins',   25,  NULL,          NULL,                    'assessment',                false),
 ('event_attend',          'community',  50,  'event',       'event_checked_in',      'event:{ref}',               false),
 ('challenge_join',        'challenges', 25,  'challenge',   'challenge_joined',      'challenge_join:{ref}',      false),
 ('challenge_complete',    'challenges', 100, 'challenge',   'challenge_completed',   'challenge_done:{ref}',      false),
 ('community_post',        'community',  5,   NULL,          NULL,                    'post:{day}',                false),
 ('action_item_complete',  'coaching',   10,  'action_item', 'action_item_completed', 'action_item:{ref}',         false),
 ('message_coach',         'coaching',   5,   NULL,          NULL,                    'message_coach:{day}',       false),
 ('review_feedback',       'coaching',   5,   NULL,          NULL,                    'review_feedback:{day}',     false),
 ('book_session',          'coaching',   15,  'call',        'call_booked',           'book:{ref}',                false),
 ('attend_session',        'coaching',   25,  'call',        'call_completed',        'attend:{ref}',              false),
 ('idle_penalty',          'workouts',   5,   NULL,          NULL,                    NULL,                        true)
ON CONFLICT (action) DO NOTHING;

CREATE OR REPLACE FUNCTION public.award_points(p_category text, p_action text, p_points integer,
  p_ref_type text DEFAULT NULL::text, p_ref_id text DEFAULT NULL::text, p_dedup_key text DEFAULT NULL::text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid      uuid := (SELECT auth.uid());
  v_rule     public.score_rules%ROWTYPE;
  v_today    date := (now() AT TIME ZONE 'UTC')::date;   -- the device's day is within one day of this
  v_refkey   text;           -- what {ref} stands for in the key
  v_refid    text;           -- what is stored as ref_id
  v_key      text;           -- the key that is stored
  v_cand     text;
  v_day      date;           -- the device day a daily key names
  v_ok       boolean;
  v_event    uuid;
  v_period   text := to_char(now(), 'YYYY-MM');
  v_cycle    int;
  v_lifetime int;
  v_level    int;
  v_rank     text;
  v_off      int;
  b          record;
BEGIN
  IF v_uid IS NULL OR p_points IS NULL OR p_points <= 0 THEN
    RETURN 0;
  END IF;
  PERFORM public.assert_supported_app_build();             -- 236: a no-op unless the owner enforces it

  SELECT * INTO v_rule FROM public.score_rules r WHERE r.action = p_action AND NOT r.is_penalty;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'award_points: unknown scoring action' USING ERRCODE = '22023';
  END IF;
  IF p_dedup_key IS NULL THEN
    RAISE EXCEPTION 'award_points: % needs its key', v_rule.action USING ERRCODE = '22023';
  END IF;

  -- One award at a time per member: "since the last award" and "not yet paid" are race-free.
  PERFORM pg_advisory_xact_lock(hashtextextended('award_points:' || v_uid::text, 0));

  -- 1. The reference: the caller's own row, and what {ref} stands for in the key.
  IF v_rule.evidence IS NOT NULL THEN
    IF p_ref_id IS NULL OR p_ref_id = '' THEN
      RAISE EXCEPTION 'award_points: % needs its reference', v_rule.action USING ERRCODE = '22023';
    END IF;
    v_refkey := p_ref_id;
    v_refid  := p_ref_id;
    CASE v_rule.evidence
      WHEN 'session_opened' THEN
        v_ok := EXISTS (
          SELECT 1 FROM public.workout_sessions s
           WHERE s.user_id = v_uid AND s.workout_id = p_ref_id
             AND s.started_at > coalesce((SELECT max(e.created_at) FROM public.score_events e
                                           WHERE e.user_id = v_uid AND e.action = v_rule.action
                                             AND e.ref_id = p_ref_id), '-infinity'::timestamptz));
      WHEN 'session_completed' THEN
        v_ok := EXISTS (SELECT 1 FROM public.workout_sessions s
                         WHERE s.user_id = v_uid AND s.workout_id = p_ref_id AND s.status = 'completed');
      WHEN 'own_meal' THEN
        IF p_ref_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
          v_ok := EXISTS (SELECT 1 FROM public.nutrition_logs m
                           WHERE m.user_id = v_uid AND m.id = p_ref_id::uuid);
          v_refkey := lower(p_ref_id);
        ELSE
          -- A build before E4 names the meal by a timestamp: the award binds to the member's newest
          -- meal that has not paid yet, and is stored under that meal's own key.
          IF p_dedup_key IS DISTINCT FROM 'meal:' || p_ref_id THEN
            RAISE EXCEPTION 'award_points: the key is not this award''s key' USING ERRCODE = '22023';
          END IF;
          SELECT m.id::text INTO v_refkey
            FROM public.nutrition_logs m
           WHERE m.user_id = v_uid
             AND NOT EXISTS (SELECT 1 FROM public.score_events e
                              WHERE e.user_id = v_uid AND e.dedup_key = 'meal:' || m.id::text)
           ORDER BY m.created_at DESC NULLS LAST, m.id
           LIMIT 1;
          v_ok    := v_refkey IS NOT NULL;
          v_refid := v_refkey;
        END IF;
      WHEN 'habit_done_on_day' THEN
        v_ok := EXISTS (SELECT 1 FROM public.client_habits h
                         WHERE h.client_id = v_uid AND h.id::text = p_ref_id);
      WHEN 'checkin_this_week' THEN
        v_ok := p_ref_id ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
                AND p_ref_id IN (SELECT to_char(date_trunc('week', v_today + o), 'YYYY-MM-DD')
                                   FROM generate_series(-1, 1) o)
                AND EXISTS (SELECT 1 FROM public.weekly_checkins c
                             WHERE c.user_id = v_uid AND to_char(c.week_start_date, 'YYYY-MM-DD') = p_ref_id);
      WHEN 'event_checked_in' THEN
        v_ok := EXISTS (SELECT 1 FROM public.event_registrations r
                         WHERE r.user_id = v_uid AND r.event_id::text = p_ref_id
                           AND r.checked_in_at IS NOT NULL
                           AND r.status IS DISTINCT FROM 'cancelled');
      WHEN 'challenge_joined' THEN
        v_ok := EXISTS (SELECT 1 FROM public.challenge_participants cp
                         WHERE cp.user_id = v_uid AND cp.challenge_id::text = p_ref_id);
      WHEN 'challenge_completed' THEN
        v_ok := EXISTS (SELECT 1 FROM public.challenge_participants cp
                          JOIN public.challenges c ON c.id = cp.challenge_id
                         WHERE cp.user_id = v_uid AND cp.challenge_id::text = p_ref_id
                           AND cp.current_progress < 'Infinity'::numeric          -- not NaN / Infinity
                           AND cp.current_progress >= coalesce(c.target_value, 1));
      WHEN 'action_item_completed' THEN
        v_ok := EXISTS (SELECT 1 FROM public.action_items a
                         WHERE a.client_id = v_uid AND a.id::text = p_ref_id AND a.status = 'completed');
      WHEN 'call_booked' THEN
        SELECT c.availability_slot_id::text INTO v_refkey
          FROM public.coaching_calls c
         WHERE c.client_id = v_uid
           AND c.status IS DISTINCT FROM 'cancelled'
           AND c.availability_slot_id IS NOT NULL
           AND (c.id::text = p_ref_id OR c.availability_slot_id::text = p_ref_id)
         ORDER BY (c.id::text = p_ref_id) DESC
         LIMIT 1;
        v_ok := v_refkey IS NOT NULL;
      WHEN 'call_completed' THEN
        v_ok := EXISTS (SELECT 1 FROM public.coaching_calls c
                         WHERE c.client_id = v_uid AND c.id::text = p_ref_id AND c.status = 'completed');
      ELSE
        v_ok := false;
    END CASE;
    IF NOT coalesce(v_ok, false) THEN
      RAISE EXCEPTION 'award_points: % is not the caller''s own % in the state this award needs',
        v_rule.action, v_rule.ref_type USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 2. The key: the action's own template, the verified reference LAST (a reference cannot carry a
  --    server token), and for {day}/{week} a day the device can be on.
  IF v_rule.evidence = 'own_meal' AND v_refkey IS DISTINCT FROM lower(p_ref_id) THEN
    v_key := 'meal:' || v_refkey;                          -- legacy timestamp: the meal's own key
  ELSIF strpos(v_rule.key_template, '{day}') > 0 OR strpos(v_rule.key_template, '{week}') > 0 THEN
    FOR v_off IN -1 .. 1 LOOP
      v_cand := replace(replace(replace(v_rule.key_template,
                  '{day}',  to_char(v_today + v_off, 'YYYY-MM-DD')),
                  '{week}', to_char(date_trunc('week', v_today + v_off), 'YYYY-FMMM-FMDD')),
                  '{ref}',  coalesce(v_refkey, ''));
      IF v_cand = p_dedup_key THEN
        v_key := v_cand;
        v_day := v_today + v_off;
        EXIT;
      END IF;
    END LOOP;
  ELSE
    v_cand := replace(v_rule.key_template, '{ref}', coalesce(v_refkey, ''));
    IF v_cand = p_dedup_key OR (v_rule.evidence = 'own_meal' AND v_cand = lower(p_dedup_key)) THEN
      v_key := v_cand;
    END IF;
  END IF;
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'award_points: the key is not this award''s key' USING ERRCODE = '22023';
  END IF;

  -- 3. Evidence that depends on the key's day.
  IF v_rule.evidence = 'habit_done_on_day' AND NOT EXISTS (
       SELECT 1 FROM public.habit_logs l
        WHERE l.user_id = v_uid AND l.habit_id::text = p_ref_id
          AND l.logged_date = v_day AND l.completed IS TRUE) THEN
    RAISE EXCEPTION 'award_points: habit_complete needs the habit logged done that day'
      USING ERRCODE = '42501';
  END IF;

  -- 4. The event: once per key, whoever arrives first.
  INSERT INTO public.score_events (user_id, category, action, points, ref_type, ref_id, dedup_key)
  VALUES (v_uid, v_rule.category, v_rule.action, v_rule.points, v_rule.ref_type, v_refid, v_key)
  ON CONFLICT (user_id, dedup_key) WHERE dedup_key IS NOT NULL DO NOTHING
  RETURNING id INTO v_event;
  IF v_event IS NULL THEN
    RETURN 0;                                  -- already paid: totals and badges untouched
  END IF;

  -- 5. Totals, level, rank and badges: 035's logic, with the rule's points.
  INSERT INTO public.score_cycles (user_id, period, score) VALUES (v_uid, v_period, v_rule.points)
    ON CONFLICT (user_id, period) DO UPDATE SET score = score_cycles.score + EXCLUDED.score
    RETURNING score INTO v_cycle;
  INSERT INTO public.user_scores (user_id, current_period, current_cycle_score, lifetime_score)
    VALUES (v_uid, v_period, v_cycle, v_rule.points)
    ON CONFLICT (user_id) DO UPDATE SET
      lifetime_score      = user_scores.lifetime_score + v_rule.points,
      current_period      = v_period,
      current_cycle_score = v_cycle,
      updated_at          = now()
    RETURNING lifetime_score INTO v_lifetime;
  v_level := floor(v_lifetime / 500.0)::int + 1;
  v_rank  := CASE
    WHEN v_level >= 10 THEN 'Diamond'
    WHEN v_level >= 7  THEN 'Platinum'
    WHEN v_level >= 5  THEN 'Gold'
    WHEN v_level >= 3  THEN 'Silver'
    ELSE 'Bronze' END;
  UPDATE public.user_scores SET level = v_level, rank = v_rank WHERE user_id = v_uid;
  FOR b IN SELECT * FROM public.badges LOOP
    IF NOT EXISTS (SELECT 1 FROM public.user_badges ub WHERE ub.user_id = v_uid AND ub.badge_id = b.id) THEN
      IF (b.threshold_type = 'lifetime' AND v_lifetime >= b.threshold_value)
         OR (b.threshold_type = 'action_count'
             AND (SELECT count(*) FROM public.score_events e
                   WHERE e.user_id = v_uid AND e.action = b.threshold_action) >= b.threshold_value) THEN
        INSERT INTO public.user_badges (user_id, badge_id) VALUES (v_uid, b.id) ON CONFLICT DO NOTHING;
      END IF;
    END IF;
  END LOOP;

  RETURN v_rule.points;
END
$function$;

CREATE OR REPLACE FUNCTION public.penalize_points(p_category text, p_action text, p_points integer,
  p_dedup_key text DEFAULT NULL::text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_uid    uuid := (select auth.uid());
  v_rule   public.score_rules%rowtype;
  v_period text := to_char(now(), 'YYYY-MM');
  v_cycle  int;
  v_life   int;
  v_level  int;
  v_rank   text;
begin
  if v_uid is null or p_points is null or p_points <= 0 then return 0; end if;
  perform public.assert_supported_app_build();             -- 236: a no-op unless the owner enforces it

  select * into v_rule from public.score_rules r where r.action = p_action and r.is_penalty;
  if not found then
    raise exception 'penalize_points: unknown penalty' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('award_points:' || v_uid::text, 0));

  -- 237: the rule's size, the rule's category, and no caller key (a penalty cannot occupy an award's key).
  insert into public.score_events (user_id, category, action, points, dedup_key)
    values (v_uid, v_rule.category, v_rule.action, -v_rule.points, null);

  insert into public.score_cycles (user_id, period, score) values (v_uid, v_period, 0)
    on conflict (user_id, period) do update
      set score = greatest(0, score_cycles.score - v_rule.points)
    returning score into v_cycle;

  -- 216: this period's score, as award_points keeps it -- never last period's total.
  insert into public.user_scores (user_id, current_period, current_cycle_score, lifetime_score)
    values (v_uid, v_period, coalesce(v_cycle, 0), 0)
    on conflict (user_id) do update set
      lifetime_score      = greatest(0, user_scores.lifetime_score - v_rule.points),
      current_cycle_score = coalesce(v_cycle, 0),
      current_period      = v_period,
      updated_at          = now()
    returning lifetime_score into v_life;

  v_level := floor(coalesce(v_life, 0) / 500.0)::int + 1;
  v_rank  := case
    when v_level >= 10 then 'Diamond'
    when v_level >= 7  then 'Platinum'
    when v_level >= 5  then 'Gold'
    when v_level >= 3  then 'Silver'
    else 'Bronze' end;
  update public.user_scores set level = v_level, rank = v_rank where user_id = v_uid;

  return v_rule.points;
end;
$function$;

COMMENT ON TABLE public.score_rules IS
  '237: the app''s own scoring values (score_engine.dart), read by award_points/penalize_points so the '
  'client no longer chooses points, category or key. Values are R-RM3-01 (owner); changing a row changes '
  'what every build is paid.';

COMMIT;
