-- Migration 216. A penalty this month is taken from THIS month's score, not last month's.
-- (Scoring review 3, R3-D8.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["216"]. Redefines public.penalize_points(text,text,integer,text)
-- (054) in place: same signature, same SECURITY DEFINER and search_path, so its grants (116)
-- are kept. No other change.
--
-- THE DEFECT (supabase/tests/local/followups_211_217_replay.sql, rows P01-P02)
--   award_points (035) keeps user_scores.current_cycle_score equal to the score_cycles row of
--   the CURRENT period (it writes current_cycle_score := that row's score). penalize_points
--   (054) floors the period's score_cycles row correctly, but then sets
--       current_cycle_score = greatest(0, user_scores.current_cycle_score - p_points)
--   -- the STORED value, which still holds LAST month's total when the member's first score
--   event of a new month is a penalty. A member with 5000 last month and a 1-point penalty on
--   the 1st shows 4999 for this month (and current_period is moved to this month), until an
--   award happens to overwrite it.
--
-- THE FIX: the same cycle logic as award_points -- current_cycle_score := the current period's
--   score_cycles score (already floored at 0 by the same statement). Lifetime, level, rank,
--   dedup and the event row are unchanged.
--
-- Reversible: re-run 054's CREATE OR REPLACE FUNCTION public.penalize_points(...).

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (integration review IR-6): migration 237 redefines penalize_points() after this
  -- file. Applied AFTER migration 237, this file would silently put back the older body (the client-chosen penalty size and key 237 removed).
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname = 'penalize_points'
                AND p.prosrc LIKE '%score_rules%') THEN
    RAISE EXCEPTION 'migration 216 must not be applied after migration 237: public.penalize_points() already carries 237''s rule';
  END IF;
END
$order$;

CREATE OR REPLACE FUNCTION public.penalize_points(p_category text, p_action text, p_points integer, p_dedup_key text DEFAULT NULL::text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_uid    uuid := auth.uid();
  v_period text := to_char(now(), 'YYYY-MM');
  v_cycle  int;
  v_life   int;
  v_level  int;
  v_rank   text;
begin
  if v_uid is null or p_points <= 0 then return 0; end if;

  if p_dedup_key is not null and exists (
       select 1 from score_events where user_id = v_uid and dedup_key = p_dedup_key) then
    return 0;
  end if;

  insert into score_events (user_id, category, action, points, dedup_key)
    values (v_uid, p_category, p_action, -p_points, p_dedup_key);

  insert into score_cycles (user_id, period, score) values (v_uid, v_period, 0)
    on conflict (user_id, period) do update
      set score = greatest(0, score_cycles.score - p_points)
    returning score into v_cycle;

  -- 216: this period's score, as award_points (035) keeps it -- never last period's total.
  insert into user_scores (user_id, current_period, current_cycle_score, lifetime_score)
    values (v_uid, v_period, coalesce(v_cycle, 0), 0)
    on conflict (user_id) do update set
      lifetime_score      = greatest(0, user_scores.lifetime_score - p_points),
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
  update user_scores set level = v_level, rank = v_rank where user_id = v_uid;

  return p_points;
end;
$function$;

COMMIT;
