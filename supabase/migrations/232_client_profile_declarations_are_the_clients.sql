-- Migration 232. A coach cannot rewrite what a client declares about itself: its identity and contact
-- details, its health intake (PAR-Q, medical conditions, injuries, allergies, body metrics, goals), its
-- consent, and its preferences. (Phase 5 WS3 client-data access audit, coach WRITE paths.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["232"]. One BEFORE UPDATE trigger on public.user_profiles; no policy,
-- grant or data change.
--
-- DEPENDS ON (by number): 015 ("coaches can update client profiles": an active coach may UPDATE its
--   client's whole profile row), 115 (enforce_profile_privilege pins role, tier, Stripe, email,
--   ratings, ai_client_summary, assigned_coach_id; apply_parq_risk derives risk from the answers),
--   116 is_admin(), 153 admin_can() + 155 (support holds Users/update). Independent of 193-231.
--
-- THE DEFECT (supabase/tests/local/client_data_access_231_replay.sql rows PR01-PR05; on 000-231 the
--   refusal rows FAIL). 015's policy has no column restriction, and 115 pinned only the privilege
--   columns. So the client's ACTIVE coach rewrites the client's PAR-Q answers (and with them the
--   server-derived risk level that gates training, 115 Q-4), medical conditions, injuries, food
--   allergies, date of birth, name, phone, avatar, goals, and sets consent_agreed / consent_date on
--   the client's behalf -- then reads its own forgery back through get_client_assessment. No screen
--   writes another account's profile (every app update is .eq('id', <own uid>): settings, personal
--   info, notification preferences, intake, coaching mode, coach business), so nothing the app does
--   depends on it.
--
-- THE RULE (decision-free: these are the client's own declarations under every policy). When a
--   signed-in caller who is NOT the profile's owner and NOT an admin changes any column below, 42501.
--   The service path (auth.uid() NULL), the owner, and admins (is_admin(); admin_set_user_role) are
--   unchanged; so is the Admin layer's rename (admin_update_user_name, authorized by
--   admin_can('Users','update') -- the support role -- which may change first_name/last_name only;
--   integration review IR-3, row PR06); so is a client's review recalculating its coach's rating
--   (recalc_coach_rating writes only rating_avg / review_count).
--
-- WHAT IS LEFT TO THE OWNER (NEW-COACH-EDITABLE-CLIENT-FIELDS): the remaining columns a coach could
--   still write on a client's row through 015 -- coaching_mode (dual source, OD-13 / SEC-R3: not
--   touched here), fitness_level, and coach-business columns that mean nothing on a client's row.
--   Proposed default: drop 015's policy once OD-13 decides who sets coaching_mode.
--
-- ROLLBACK: DROP TRIGGER trg_profile_client_declarations ON public.user_profiles;
--           DROP FUNCTION public.profile_client_declarations_are_the_clients();

BEGIN;

CREATE OR REPLACE FUNCTION public.profile_client_declarations_are_the_clients()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_changed text[];
  v_declared constant text[] := ARRAY[
    -- identity and contact
    'first_name', 'last_name', 'avatar_url', 'phone', 'date_of_birth', 'age', 'gender', 'bio', 'tagline',
    -- health intake and body metrics
    'parq_answers', 'medical_conditions', 'has_injuries', 'injury_locations', 'injury_description',
    'food_allergies', 'height_cm', 'weight_kg', 'current_weight_kg',
    'goal_weight_kg', 'weight_goal_kg', 'sleep_hours', 'stress_level', 'occupation', 'activity_level',
    'experience_level', 'worked_with_coach_before', 'training_days_per_week', 'training_location',
    'activities', 'biggest_challenges',
    -- goals
    'fitness_goal', 'nutrition_goal', 'protein_confidence', 'target_timeline',
    -- consent and onboarding
    'consent_agreed', 'consent_date', 'onboarding_complete', 'onboarding_step',
    -- preferences
    'unit_preference', 'notif_workout_reminders', 'notif_checkin_reminders', 'notif_coach_messages',
    'notif_progress_updates', 'notif_challenges', 'notif_community',
    -- (listed last: the CON-03 guard reads a column name followed by "check" text as a CHECK)
    'dietary_restrictions'];
BEGIN
  IF v_uid IS NULL OR v_uid = OLD.id OR public.is_admin() THEN
    RETURN NEW;
  END IF;
  SELECT array_agg(k) INTO v_changed
    FROM jsonb_each(to_jsonb(NEW)) AS e(k, v)
   WHERE k = ANY (v_declared) AND e.v IS DISTINCT FROM (to_jsonb(OLD) -> e.k);
  -- The Admin layer's rename (admin_update_user_name, 161/162) is authorized by
  -- admin_can('Users','update') -- the `support` role (155) -- not by role = 'admin'. A change of the
  -- name columns ONLY passes for that capability (integration review IR-3); nothing else does.
  IF v_changed IS NOT NULL AND v_changed <@ ARRAY['first_name', 'last_name']
     AND public.admin_can('Users', 'update') THEN
    RETURN NEW;
  END IF;
  IF v_changed IS NOT NULL THEN
    RAISE EXCEPTION 'user_profiles: % belong(s) to the client and are not coach-writable',
      array_to_string(v_changed, ', ') USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.profile_client_declarations_are_the_clients() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_profile_client_declarations ON public.user_profiles;
CREATE TRIGGER trg_profile_client_declarations
  BEFORE UPDATE ON public.user_profiles
  FOR EACH ROW EXECUTE FUNCTION public.profile_client_declarations_are_the_clients();

COMMIT;
