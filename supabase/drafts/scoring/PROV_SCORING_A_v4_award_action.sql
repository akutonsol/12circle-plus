-- PROVISIONAL "PROV-SCORING-A v4" -- a DRAFT, NOT a migration, NOT numbered, NOT applied anywhere but a
-- loopback scratch copy. Phase 5 scoring workstream (2026-12-03). Lives in supabase/drafts/, which no
-- migration guard scans (check-migration-manifest / hygiene / durability / posture / wave-coverage all
-- read supabase/migrations/ only).
-- Supersedes cplus-run/designs/sql/PROV_SCORING_A_v4.sql (core follow-ups, V06/V07 only) for testing;
-- the originals are untouched.
--
-- BUILT ON migrations 235-240 (this branch). 237 already moved the decision-free part of A into the
-- live award_points: server points and category, the action's own key, the caller's own evidence in the
-- required state -- including REVIEW_3 D5 (attend_session needs a call the COACH completed: a cancelled
-- or not-yet-held call never pays) and V07 (book_session needs a call on a slot). A v4 adds the
-- CONTRACT that takes the remaining client inputs away and the POLICY KNOBS the owner must set:
--
--   award_action(p_action, p_ref)    the app names WHAT happened and WHICH row; nothing else. The server
--                                    builds the key from its own clock (score_policy.day_clock) and the
--                                    reference, then pays through award_points (237's evidence checks).
--                                    The client no longer sends points, category, ref_type or a key, and
--                                    can no longer pick its "device day" inside 237's UTC+-1 window.
--   penalize_action(p_action)        the idle penalty through the same rule table.
--
-- OWNER PARAMETERS (each is a labelled PLACEHOLDER set to the CURRENT app behaviour, NOT a decision):
--   score_rules.points               R-RM3-01 / OD-22 (points per action)       placeholder: the app's values (237)
--   score_rules.daily_cap            R-RM3-01 b (per-action daily cap)           placeholder: NULL = none (today)
--   score_policy.member_daily_ceiling  R-RM3-01 b (per-member daily ceiling)    placeholder: NULL = none (today)
--   score_policy.day_clock           R-RM3-01 c (clock / time zone)              placeholder: 'utc' (closest server
--                                    clock to today's DEVICE day; 'member_tz' reads user_profiles.time_zone)
--   score_policy.dead_actions_payable  R-RM3-01 d (actions no app path sends)  placeholder: true (payable today)
--   score_policy.idle_penalty_enabled  R-RM3-01 e (idle penalty after B)        placeholder: true (penalised today)
--   score_policy.sybil_mode          OD-40 (whose evidence counts)               placeholder: 'none' (today)
--       'approved_coach'     a coach's/host's evidence (completed call, coach-made action item, a challenge's
--                            creator) counts only if that party is an approved coach (coach_eligibility --
--                            B5R-B / Option C, NOT in this candidate: without it, NO such evidence counts)
--                            or an admin; event check-ins count only when the host is an admin (no vendor
--                            approval exists)
--       'paid_relationship'  ... only if the member PAYS that coach (an active/trialing subscription or a
--                            paid payment naming the coach); an event check-in only for a PAID registration
--   Member-created action items (created_by='client') and member-created challenges count under neither
--   sybil mode (the party is the member itself).
--   Repeat scoring (R-RM3-01 f), historical points (g) and daily_scores derivation (h) are not changed here.
--
-- APP CHANGE THAT PAIRS WITH THIS (not made on this branch): ScoreEngine._award calls
--   rpc('award_action', {p_action, p_ref}) with p_ref = workout.id / nutrition_logs.id / client_habits.id /
--   the week's Monday (YYYY-MM-DD) / event id / challenge id / action item id / coaching_calls.id; and
--   idleTimePenalty calls rpc('penalize_action', {p_action: 'idle_penalty'}). Then the min-build gate
--   (236, OD-24) retires old builds, then PROV-SCORING-B revokes award_points / penalize_points.
-- Reversible: DROP FUNCTION public.award_action(text,text), public.penalize_action(text),
--   public.score_party_trusted(text,text,uuid); DROP TABLE public.score_policy; ALTER TABLE public.score_rules
--   DROP COLUMN daily_cap, DROP COLUMN live_in_app; ALTER TABLE public.user_profiles DROP COLUMN time_zone.

BEGIN;

CREATE TABLE IF NOT EXISTS public.score_policy (
  id                    boolean PRIMARY KEY DEFAULT true CHECK (id),
  day_clock             text    NOT NULL DEFAULT 'utc' CHECK (day_clock IN ('utc', 'member_tz')),
  member_daily_ceiling  integer CHECK (member_daily_ceiling IS NULL OR member_daily_ceiling > 0),
  dead_actions_payable  boolean NOT NULL DEFAULT true,
  idle_penalty_enabled  boolean NOT NULL DEFAULT true,
  sybil_mode            text    NOT NULL DEFAULT 'none'
                        CHECK (sybil_mode IN ('none', 'approved_coach', 'paid_relationship')),
  updated_at            timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.score_policy (id) VALUES (true) ON CONFLICT (id) DO NOTHING;
ALTER TABLE public.score_policy ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.score_policy FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.score_policy TO authenticated;
CREATE POLICY "members read the scoring policy" ON public.score_policy FOR SELECT TO authenticated USING (true);

ALTER TABLE public.score_rules
  ADD COLUMN IF NOT EXISTS daily_cap   integer CHECK (daily_cap IS NULL OR daily_cap > 0),
  ADD COLUMN IF NOT EXISTS live_in_app boolean NOT NULL DEFAULT true;
-- No app path sends these (SCORING_VERIFICATION_P4 section 1: rows 3, 4, 11, 15, 21, 23).
UPDATE public.score_rules SET live_in_app = false
 WHERE action IN ('workout_resume_finish', 'workout_week_bonus', 'habit_streak_7',
                  'event_attend', 'review_feedback', 'attend_session');

-- The member's IANA zone, read only when score_policy.day_clock = 'member_tz'. Unknown names read as UTC.
ALTER TABLE public.user_profiles ADD COLUMN IF NOT EXISTS time_zone text;

-- Whose evidence counts (OD-40). p_kind is the rule's evidence; p_ref the verified reference.
CREATE OR REPLACE FUNCTION public.score_party_trusted(p_kind text, p_ref text, p_member uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_mode  text := (SELECT sybil_mode FROM public.score_policy WHERE id);
  v_party uuid;
  v_paid_registration boolean := false;
  v_ok    boolean := false;
BEGIN
  IF v_mode IS NULL OR v_mode = 'none' THEN RETURN true; END IF;
  CASE p_kind
    WHEN 'call_completed' THEN
      SELECT c.coach_id INTO v_party FROM public.coaching_calls c WHERE c.id::text = p_ref;
    WHEN 'action_item_completed' THEN
      SELECT CASE WHEN a.created_by = 'client' THEN p_member ELSE a.coach_id END INTO v_party
        FROM public.action_items a WHERE a.id::text = p_ref;
    WHEN 'challenge_joined', 'challenge_completed' THEN
      SELECT c.coach_id INTO v_party FROM public.challenges c WHERE c.id::text = p_ref;
    WHEN 'event_checked_in' THEN
      SELECT e.vendor_id, coalesce(r.paid, false) INTO v_party, v_paid_registration
        FROM public.events e
        LEFT JOIN public.event_registrations r ON r.event_id = e.id AND r.user_id = p_member
       WHERE e.id::text = p_ref;
    ELSE
      RETURN true;                               -- the member's own record: no second party to trust
  END CASE;
  IF v_party IS NULL OR v_party = p_member THEN RETURN false; END IF;
  IF EXISTS (SELECT 1 FROM public.user_profiles p WHERE p.id = v_party AND p.role = 'admin') THEN
    RETURN true;
  END IF;
  IF v_mode = 'approved_coach' THEN
    IF p_kind = 'event_checked_in' THEN RETURN false; END IF;    -- no vendor approval exists
    IF to_regclass('public.coach_eligibility') IS NULL THEN RETURN false; END IF;
    EXECUTE 'SELECT EXISTS (SELECT 1 FROM public.coach_eligibility WHERE coach_id = $1 AND status = ''approved'')'
       INTO v_ok USING v_party;
    RETURN coalesce(v_ok, false);
  END IF;
  -- paid_relationship
  IF p_kind = 'event_checked_in' THEN RETURN v_paid_registration; END IF;
  RETURN EXISTS (SELECT 1 FROM public.subscriptions s
                  WHERE s.user_id = p_member AND s.coach_id = v_party AND s.status IN ('active', 'trialing'))
      OR EXISTS (SELECT 1 FROM public.payments pm
                  WHERE pm.user_id = p_member AND pm.coach_id = v_party AND pm.status = 'paid');
END
$function$;
REVOKE ALL ON FUNCTION public.score_party_trusted(text, text, uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.award_action(p_action text, p_ref text DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid    uuid := (SELECT auth.uid());
  v_rule   public.score_rules%ROWTYPE;
  v_policy public.score_policy%ROWTYPE;
  v_tz     text;
  v_day    date;
  v_from   timestamptz;
  v_refkey text := p_ref;
  v_key    text;
BEGIN
  IF v_uid IS NULL THEN RETURN 0; END IF;
  PERFORM public.assert_supported_app_build();
  SELECT * INTO v_rule FROM public.score_rules r WHERE r.action = p_action AND NOT r.is_penalty;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'award_action: unknown scoring action' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_policy FROM public.score_policy WHERE id;
  IF NOT v_policy.dead_actions_payable AND NOT v_rule.live_in_app THEN
    RAISE EXCEPTION 'award_action: % is not payable' , v_rule.action USING ERRCODE = '22023';
  END IF;

  -- The server's day: UTC, or the member's own zone (an unknown zone reads as UTC).
  v_tz := 'UTC';
  IF v_policy.day_clock = 'member_tz' THEN
    SELECT p.time_zone INTO v_tz FROM public.user_profiles p WHERE p.id = v_uid;
    IF v_tz IS NULL OR NOT EXISTS (SELECT 1 FROM pg_timezone_names z WHERE z.name = v_tz) THEN v_tz := 'UTC'; END IF;
  END IF;
  v_day  := (now() AT TIME ZONE v_tz)::date;
  v_from := v_day::timestamp AT TIME ZONE v_tz;              -- the member's day starts here

  IF v_rule.evidence IS NOT NULL THEN
    IF p_ref IS NULL OR p_ref = '' THEN
      RAISE EXCEPTION 'award_action: % needs its reference', v_rule.action USING ERRCODE = '22023';
    END IF;
    IF NOT public.score_party_trusted(v_rule.evidence, p_ref, v_uid) THEN
      RAISE EXCEPTION 'award_action: % evidence is not from a trusted party', v_rule.action USING ERRCODE = '42501';
    END IF;
    IF v_rule.evidence = 'call_booked' THEN                  -- the key is the call's slot (the app's key)
      SELECT c.availability_slot_id::text INTO v_refkey FROM public.coaching_calls c
       WHERE c.id::text = p_ref AND c.client_id = v_uid;
    ELSIF v_rule.evidence = 'own_meal' THEN
      IF p_ref !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'award_action: meal_log names the meal row' USING ERRCODE = '22023';
      END IF;
      v_refkey := lower(p_ref);
    END IF;
  ELSE
    v_refkey := NULL;                                        -- a self-reported action takes no reference
  END IF;

  -- Caps (placeholders NULL = none): counted on the server's day, from the server's created_at.
  IF v_rule.daily_cap IS NOT NULL AND (SELECT count(*) FROM public.score_events e
       WHERE e.user_id = v_uid AND e.action = v_rule.action AND e.created_at >= v_from) >= v_rule.daily_cap THEN
    RETURN 0;
  END IF;
  IF v_policy.member_daily_ceiling IS NOT NULL AND (SELECT coalesce(sum(e.points), 0) FROM public.score_events e
       WHERE e.user_id = v_uid AND e.points > 0 AND e.created_at >= v_from) + v_rule.points > v_policy.member_daily_ceiling THEN
    RETURN 0;
  END IF;

  v_key := replace(replace(replace(v_rule.key_template,
             '{day}',  to_char(v_day, 'YYYY-MM-DD')),
             '{week}', to_char(date_trunc('week', v_day), 'YYYY-FMMM-FMDD')),
             '{ref}',  coalesce(v_refkey, ''));
  -- 237 re-checks the evidence, the key and the window, and pays the rule's points once per key.
  RETURN public.award_points(v_rule.category, v_rule.action, v_rule.points, v_rule.ref_type,
                             CASE WHEN v_rule.evidence IS NULL THEN NULL ELSE p_ref END, v_key);
END
$function$;
REVOKE ALL ON FUNCTION public.award_action(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.award_action(text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.penalize_action(p_action text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_rule public.score_rules%ROWTYPE;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN RETURN 0; END IF;
  SELECT * INTO v_rule FROM public.score_rules r WHERE r.action = p_action AND r.is_penalty;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'penalize_action: unknown penalty' USING ERRCODE = '22023';
  END IF;
  IF NOT (SELECT idle_penalty_enabled FROM public.score_policy WHERE id) THEN
    RETURN 0;                                                -- R-RM3-01 e: the owner turned it off
  END IF;
  RETURN public.penalize_points(v_rule.category, v_rule.action, v_rule.points, NULL);
END
$function$;
REVOKE ALL ON FUNCTION public.penalize_action(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.penalize_action(text) TO authenticated;

COMMIT;
