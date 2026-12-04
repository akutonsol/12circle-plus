-- SCORING RECONCILIATION -- a READ-ONLY report (Phase 5 scoring workstream, OD-22 item g / h).
-- It recomputes what server-side evidence supports and compares it with what is stored. It writes NOTHING:
-- the whole report runs inside a READ ONLY transaction that is rolled back, and it creates no object.
-- It needs no migration from this branch: the app's scoring rules (score_engine.dart, = 222's score_rules)
-- are inlined below, so it runs on a database at 192 (QA today) as well as on 225.
--
-- Running it on QA or production is a READ of live data: it needs its own authorization (owner), a
-- rotated read-only credential, and no other live-qa job running. Output identifies members by user_id
-- only (no names/emails). Do not rewrite history from it: repair (recompute / cap / leave) is OD-22 g.
--
--   psql -X -tA -v top=25 -f RECONCILIATION_readonly.sql <db>
-- Output lines:  SECTION|metric|value   and   MEMBER|user_id|stored_lifetime|event_sum|supported|unsupported_events|reasons
--
-- What "supported" means (the decision-free evidence of 222, applied to history):
--   * the action exists in the app's rules and the event carries the rule's points;
--   * a referenced action's row still exists, is the member's, and is in the required state today
--     (completed session; own meal; own habit; own check-in for that week; registration checked in and not
--     cancelled; participation; participation at target; completed action item; non-cancelled slot call;
--     coach-completed call);
--   * at most one supported event per key (the dedup index guarantees this already).
-- Self-reported actions (no reference) are counted as supported when their points are the rule's: the
-- report cannot verify them, and says how many there are.
-- Limits: evidence can have changed since the award (a session deleted, a call cancelled after it was
-- attended); such events show as unsupported with the reason, which is a review list, not a verdict.

\if :{?top}
\else
  \set top 25
\endif
BEGIN TRANSACTION READ ONLY;

WITH rules(action, category, points, evidence) AS (VALUES
  ('workout_start','workouts',5,'session_opened'), ('workout_complete','workouts',25,'session_completed'),
  ('workout_resume_finish','workouts',15,'session_completed'), ('workout_week_bonus','workouts',50,NULL),
  ('meal_log','nutrition',5,'own_meal'), ('protein_goal','nutrition',15,NULL), ('water_goal','nutrition',10,NULL),
  ('nutrition_day','nutrition',20,NULL), ('habit_complete','habits',5,'own_habit'), ('habits_all','habits',20,NULL),
  ('habit_streak_7','habits',50,NULL), ('checkin_weekly','checkins',25,'own_checkin'), ('photos_upload','checkins',20,NULL),
  ('assessment','checkins',25,NULL), ('event_attend','community',50,'event_checked_in'),
  ('challenge_join','challenges',25,'challenge_joined'), ('challenge_complete','challenges',100,'challenge_completed'),
  ('community_post','community',5,NULL), ('action_item_complete','coaching',10,'action_item_completed'),
  ('message_coach','coaching',5,NULL), ('review_feedback','coaching',5,NULL), ('book_session','coaching',15,'call_booked'),
  ('attend_session','coaching',25,'call_completed'), ('idle_penalty','workouts',-5,NULL)
),
ev AS (
  SELECT e.id, e.user_id, e.action, e.points, e.category, e.ref_id, e.dedup_key, e.created_at,
         r.points AS rule_points, r.category AS rule_category, r.evidence,
         CASE
           WHEN r.action IS NULL THEN 'unknown_action'
           WHEN e.points <> r.points THEN 'points_not_rule'
           WHEN r.evidence IS NULL THEN NULL
           WHEN e.ref_id IS NULL THEN 'no_reference'
           WHEN r.evidence IN ('session_opened','session_completed') AND NOT EXISTS (
                  SELECT 1 FROM public.workout_sessions s WHERE s.user_id = e.user_id AND s.workout_id::text = e.ref_id
                     AND (r.evidence = 'session_opened' OR s.status = 'completed')) THEN 'no_session_in_state'
           WHEN r.evidence = 'own_meal' AND NOT EXISTS (
                  SELECT 1 FROM public.nutrition_logs m WHERE m.user_id = e.user_id AND m.id::text = e.ref_id)
                THEN CASE WHEN e.ref_id ~ '^[0-9]+$' THEN 'meal_timestamp_ref' ELSE 'no_meal' END
           WHEN r.evidence = 'own_habit' AND NOT EXISTS (
                  SELECT 1 FROM public.client_habits h WHERE h.client_id = e.user_id AND h.id::text = e.ref_id) THEN 'no_habit'
           WHEN r.evidence = 'own_checkin' AND NOT EXISTS (
                  SELECT 1 FROM public.weekly_checkins c WHERE c.user_id = e.user_id
                     AND to_char(c.week_start_date, 'YYYY-MM-DD') = e.ref_id) THEN 'no_checkin'
           WHEN r.evidence = 'event_checked_in' AND NOT EXISTS (
                  SELECT 1 FROM public.event_registrations g WHERE g.user_id = e.user_id AND g.event_id::text = e.ref_id
                     AND g.checked_in_at IS NOT NULL AND g.status IS DISTINCT FROM 'cancelled') THEN 'event_not_checked_in'
           WHEN r.evidence = 'challenge_joined' AND NOT EXISTS (
                  SELECT 1 FROM public.challenge_participants p WHERE p.user_id = e.user_id AND p.challenge_id::text = e.ref_id)
                THEN 'not_a_participant'
           WHEN r.evidence = 'challenge_completed' AND NOT EXISTS (
                  SELECT 1 FROM public.challenge_participants p JOIN public.challenges ch ON ch.id = p.challenge_id
                   WHERE p.user_id = e.user_id AND p.challenge_id::text = e.ref_id
                     AND p.current_progress < 'Infinity'::numeric AND p.current_progress >= coalesce(ch.target_value, 1))
                THEN 'challenge_not_at_target'
           WHEN r.evidence = 'action_item_completed' AND NOT EXISTS (
                  SELECT 1 FROM public.action_items a WHERE a.client_id = e.user_id AND a.id::text = e.ref_id
                     AND a.status = 'completed') THEN 'action_item_not_completed'
           WHEN r.evidence = 'call_booked' AND NOT EXISTS (
                  SELECT 1 FROM public.coaching_calls c WHERE c.client_id = e.user_id AND c.availability_slot_id IS NOT NULL
                     AND c.status IS DISTINCT FROM 'cancelled'
                     AND (c.id::text = e.ref_id OR c.availability_slot_id::text = e.ref_id)) THEN 'no_live_slot_call'
           WHEN r.evidence = 'call_completed' AND NOT EXISTS (
                  SELECT 1 FROM public.coaching_calls c WHERE c.client_id = e.user_id AND c.id::text = e.ref_id
                     AND c.status = 'completed') THEN 'call_not_completed'
         END AS reason
    FROM public.score_events e
    LEFT JOIN rules r ON r.action = e.action
),
per_member AS (
  SELECT u.user_id,
         u.lifetime_score AS stored_lifetime,
         coalesce((SELECT sum(points) FROM public.score_events x WHERE x.user_id = u.user_id), 0) AS event_sum,
         coalesce((SELECT sum(CASE WHEN ev.reason IS NULL THEN ev.points ELSE 0 END) FROM ev WHERE ev.user_id = u.user_id), 0) AS supported,
         (SELECT count(*) FROM ev WHERE ev.user_id = u.user_id AND ev.reason IS NOT NULL) AS unsupported_events,
         (SELECT string_agg(reason || ':' || n, ',' ORDER BY n DESC) FROM (
             SELECT reason, count(*) n FROM ev WHERE ev.user_id = u.user_id AND reason IS NOT NULL GROUP BY reason) q) AS reasons
    FROM public.user_scores u
)
SELECT line FROM (
  SELECT 1 AS o, 'SECTION|members_with_scores|' || count(*) AS line FROM per_member
  UNION ALL SELECT 2, 'SECTION|stored_lifetime_total|' || coalesce(sum(stored_lifetime), 0) FROM per_member
  UNION ALL SELECT 3, 'SECTION|supported_total|' || coalesce(sum(greatest(supported, 0)), 0) FROM per_member
  UNION ALL SELECT 4, 'SECTION|members_lifetime_ne_event_sum|' || count(*) FILTER (WHERE stored_lifetime <> greatest(event_sum, 0)) FROM per_member
  UNION ALL SELECT 5, 'SECTION|members_with_unsupported_points|' || count(*) FILTER (WHERE greatest(supported, 0) < stored_lifetime) FROM per_member
  UNION ALL SELECT 6, 'SECTION|events_total|' || count(*) FROM ev
  UNION ALL SELECT 7, 'SECTION|events_self_reported_unverifiable|' || count(*) FROM ev WHERE evidence IS NULL AND reason IS NULL AND action <> 'idle_penalty'
  UNION ALL SELECT 8, 'SECTION|events_unsupported|' || count(*) FROM ev WHERE reason IS NOT NULL
  UNION ALL SELECT 9, 'REASON|' || reason || '|' || count(*) || '|points=' || sum(points) FROM ev WHERE reason IS NOT NULL GROUP BY reason
  UNION ALL SELECT 10, 'SECTION|cycles_ne_event_sum|' || count(*) FROM public.score_cycles c
           WHERE c.score <> greatest(0, coalesce((SELECT sum(points) FROM public.score_events x
                  WHERE x.user_id = c.user_id AND to_char(x.created_at, 'YYYY-MM') = c.period), 0))
  UNION ALL SELECT 11, 'SECTION|badges_not_supported|' || count(*) FROM public.user_badges ub JOIN public.badges b ON b.id = ub.badge_id
           WHERE (b.threshold_type = 'lifetime' AND coalesce((SELECT greatest(supported, 0) FROM per_member p WHERE p.user_id = ub.user_id), 0) < b.threshold_value)
              OR (b.threshold_type = 'action_count' AND (SELECT count(*) FROM ev WHERE ev.user_id = ub.user_id AND ev.action = b.threshold_action AND ev.reason IS NULL) < b.threshold_value)
  UNION ALL SELECT 12, 'SECTION|daily_scores_outside_app_bounds|' || count(*) FROM public.daily_scores d
           WHERE coalesce(d.workout_points,0) NOT BETWEEN 0 AND 30 OR coalesce(d.nutrition_points,0) NOT BETWEEN 0 AND 30
              OR coalesce(d.habits_points,0) NOT BETWEEN 0 AND 20 OR coalesce(d.checkin_points,0) NOT BETWEEN 0 AND 10
              OR coalesce(d.community_points,0) NOT BETWEEN 0 AND 10
              OR d.total_score <> coalesce(d.workout_points,0)+coalesce(d.nutrition_points,0)+coalesce(d.habits_points,0)+coalesce(d.checkin_points,0)+coalesce(d.community_points,0)
  UNION ALL SELECT 13, 'SECTION|daily_scores_future_dated|' || count(*) FROM public.daily_scores d WHERE d.score_date > (now() AT TIME ZONE 'UTC')::date + 1
  UNION ALL SELECT 14, 'SECTION|challenge_progress_not_finite_or_negative|' || count(*) FROM public.challenge_participants p
           WHERE p.current_progress < 0 OR p.current_progress >= 'Infinity'::numeric
  UNION ALL SELECT 15, 'SECTION|members_with_more_workout_logs_than_completed_sessions|' || count(*) FROM (
             SELECT l.user_id FROM public.workout_logs l GROUP BY l.user_id
             HAVING count(*) > (SELECT count(*) FROM public.workout_sessions s WHERE s.user_id = l.user_id AND s.status = 'completed')) q
  UNION ALL SELECT 100 + row_number() OVER (ORDER BY stored_lifetime - greatest(supported, 0) DESC, user_id)::int,
           'MEMBER|' || user_id || '|' || stored_lifetime || '|' || event_sum || '|' || greatest(supported, 0) || '|' || unsupported_events || '|' || coalesce(reasons, '')
      FROM per_member WHERE greatest(supported, 0) < stored_lifetime OR stored_lifetime <> greatest(event_sum, 0)
) report
WHERE o < 100 OR o <= 100 + :top
ORDER BY o, line;

ROLLBACK;
