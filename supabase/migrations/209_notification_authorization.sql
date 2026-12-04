-- Migration 209. Notification authorization is enforced by the database on EVERY path that
-- creates a notification, not only on a member's direct insert. (Core run 2026-12-03,
-- notification-security brief; cplus-run/core/REPORT_NOTIFY.md has the full path inventory.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["209"]. Requires 193 (activated_by; it refuses to apply without it) and
-- nothing else after 192. Replay-verified (supabase/tests/local/notify_209_replay.sh) on 000-209,
-- on 000-209 without 185, and on the QA shape 000-192 minus 182-186, plus 193 and 209.
--
-- THE DEFECTS (each is a FAIL row of notify_209_replay.sh on 000-208)
--   N-1  A member's direct insert chose the type, title, body and data of a notification
--        delivered to somebody else. may_notify() decided only WHO may be notified, so any
--        counterparty -- and, through may_notify's conversation arm, anyone at all, because any
--        member may open a conversation with any other -- delivered "Security alert: verify your
--        account at evil.example" as a native browser notification (notification_watcher.dart
--        shows title and body). Every app writer sends one of 14 fixed texts, so the intent is a
--        server-side template. Nothing recorded who sent a row.
--   N-2  trg_notify_coach_on_checkin notified weekly_checkins.coach_id, a column the client
--        writes freely on its own check-in: any member reached any user, with its own display
--        name (free text) in the title.
--   N-3  trg_notify_on_coach_review notified coach_reviews.coach_id, also free: any member sent
--        any user "5 review from <name>" plus 80 characters of its own text.
--   N-4  trg_notify_action_completed notified action_items.coach_id, which a client may set on
--        its own item to anyone, then complete it: "<name> completed: <any title>".
--   N-5  trg_notify_action_assigned trusted the action_items row; where migration 185 is not
--        applied (QA today), a coach inserts an item for ANY client_id and the trigger delivers
--        "New Action Item Assigned: <any title>" to that user.
--   N-6  messages' INSERT policy checks only sender_id = auth.uid(), not that the sender is in
--        the conversation: a member who has a conversation's id writes into it, and
--        trg_notify_on_message notifies participant_1 of that conversation.
--   N-7  A client re-pointed its own coaching call at any user (review F F1; coaching_calls has no
--        UPDATE WITH CHECK), which made it "the coach of a booked call" for the template below.
--
-- THE FIX
--   1. notifications.actor_id: the member whose direct insert made the row, set by the database
--      (NULL for every system path). Nobody chooses it.
--   2. notifications_member_insert (BEFORE INSERT, SECURITY INVOKER, so current_user is the role
--      that wrote the row): for a signed-in member writing to SOMEBODY ELSE, the type must be one
--      of the 14 the app sends, the relationship that type's text states must exist, and title,
--      body and data are rendered by notification_member_template() -- whatever the client sent
--      is discarded. created_at and read are the server's. A member's own feed keeps free text.
--      "Coach voice" needs a REAL relationship (active, client-started, or activated once; never
--      suspended) -- the v5 predicate -- so a coach-made pending row opens no text to a stranger.
--      Definer triggers, insert_notification() and the service role are untouched.
--   3. The four triggers above notify only a recipient the row really is related to; messages
--      need the sender to be in the conversation (a RESTRICTIVE policy, and the trigger too); a
--      call's parties cannot be changed by a member (v5's trigger, verbatim).
--   4. POLICY ARMS ISOLATED, BEHAVIOUR UNCHANGED. may_notify() is restated from named arms with
--      the same truth table as 134. The owner decisions are one switch each, all ON today:
--        notify_policy('community_comment')        F2a  a commenter notifies the post's author
--        notify_policy('class_booking')            F2b  co-bookers of a class notify each other
--        notify_policy('challenge_join')           F2c  joining a challenge notifies its coach
--        notify_policy('direct_message_stranger')  F3   a DM notifies a recipient with no other tie
--      Turning one off is a CREATE OR REPLACE of notify_policy with that line set to false.
--      F10 (the ex-coach channel's lifetime) and the v5 relationship-arm tightening live in the
--      cplus-run draft PROV_MAY_NOTIFY_RELATIONSHIP_v6.sql, which applies on top of this.
--
-- NOT CHANGED: who may be notified through the direct path (may_notify's truth table); the
-- class-booking, waitlist, exercise-approved and accept-invite paths (their recipients are
-- derived server-side); every edge function (service role, recipients read from rows members
-- cannot write). Display names are member-chosen and still appear in server texts (as before;
-- an open owner question).
--
-- PHASE 5 (independent review R2, edited in place while 209 is pending; section 6)
--   R2-2 coach-bound texts no longer carry member free text: the review notice drops the review's
--        text, the completed-action-item notice its title, the finished-workout notice to the
--        coach its workout_name, the PR notice to the coach its exercise_name; session_booked
--        names only a call type the app offers. coaching_ended needs a relationship that WAS
--        active and has ended (new server-owned coach_client_relationships.was_active). Whether a
--        client may activate a relationship itself (OD-13) is unchanged.
--   R2-3 a signed-in member may change only `read` on a notification (trg_notifications_member_update).
--
-- Reversible (corrected after migration-safety review 6, P2-B): BEFORE applying, dump
-- pg_get_functiondef() and the ACLs of every function this file replaces (may_notify; the
-- trigger functions trg_notify_coach_on_checkin, trg_notify_on_coach_review,
-- trg_notify_on_challenge_join, trg_notify_on_message from 004 and trg_notify_action_assigned /
-- trg_notify_action_completed from 017, each with its later search_path pin) and roll back FROM
-- THOSE DUMPS -- re-running 004's raw bodies would drop their search_path pins. Order: (1) restore
-- may_notify and the six trigger functions; (2) drop triggers trg_notifications_member_insert
-- and trg_coaching_calls_parties_fixed and the restrictive messages policy; (3) only then drop the
-- new helper functions (SQL-language bodies record no dependency, so dropping notify_policy first
-- breaks every member notification insert); (4) drop notifications.actor_id (attribution only).
-- Section 6 (Phase 5): dump and restore trg_notify_on_workout_complete (026, pinned by 129) and
-- detect_pr_on_set_log (190) the same way, BEFORE step (3); drop triggers
-- trg_notifications_member_update and trg_relationship_was_active, then their functions
-- notifications_member_update() and relationship_was_active(), then the column
-- coach_client_relationships.was_active (restore notification_member_template first: its
-- coaching_ended arm reads it).

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (integration review IR-6): migration 227 redefines detect_pr_on_set_log() after this
  -- file. Applied AFTER migration 227, this file would silently put back the older body (227's library-key personal records).
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname = 'detect_pr_on_set_log'
                AND p.prosrc LIKE '%library_exercise_id%') THEN
    RAISE EXCEPTION 'migration 209 must not be applied after migration 227: public.detect_pr_on_set_log() already carries 227''s rule';
  END IF;
END
$order$;

-- "Coach voice" reads coach_client_relationships.activated_by, which 193 adds and pins. A plpgsql
-- body resolves columns only when it runs, so without 193 this would apply cleanly and then refuse
-- every coach-voice notification at run time. Refuse to apply instead.
DO $requires$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'coach_client_relationships'
                    AND column_name = 'activated_by') THEN
    RAISE EXCEPTION 'migration 209 requires migration 193 (coach_client_relationships.activated_by)';
  END IF;
END
$requires$;

-- ---------------------------------------------------------------------------
-- 1. Attribution.
-- ---------------------------------------------------------------------------
ALTER TABLE public.notifications
  ADD COLUMN IF NOT EXISTS actor_id uuid REFERENCES public.user_profiles(id) ON DELETE SET NULL;

COMMENT ON COLUMN public.notifications.actor_id IS
  'The member whose own insert created this row; NULL for a system path (triggers, '
  'insert_notification, the service role). Set by trg_notifications_member_insert; a value '
  'the writer supplies is discarded (migration 209).';

-- ---------------------------------------------------------------------------
-- 2. Owner-decision switches. ALL ON = today's behaviour. Not callable by members.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.notify_policy(p_arm text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path = public, pg_temp
AS $function$
  SELECT CASE p_arm
    WHEN 'community_comment'       THEN true   -- F2a: owner decision, today ON
    WHEN 'class_booking'           THEN true   -- F2b: owner decision, today ON
    WHEN 'challenge_join'          THEN true   -- F2c: owner decision, today ON
    WHEN 'direct_message_stranger' THEN true   -- F3:  owner decision, today ON
    ELSE false
  END;
$function$;
REVOKE ALL ON FUNCTION public.notify_policy(text) FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.notify_policy(text) IS
  'Owner-decision switches for the notification arms that let a member reach somebody it has '
  'no coaching tie with (F2a/F2b/F2c/F3, migration 209). true = today''s behaviour.';

-- ---------------------------------------------------------------------------
-- 3. may_notify, restated from named arms. Truth table identical to 134.
-- ---------------------------------------------------------------------------
-- A coaching tie: a relationship row (any status, either direction), a call (either
-- direction), or an ACTIVE team membership (D1(ii)). Arms carried verbatim from 134.
CREATE OR REPLACE FUNCTION public.notify_counterparty(recipient uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
  SELECT EXISTS (SELECT 1 FROM public.coach_client_relationships r
                  WHERE (r.coach_id  = (SELECT auth.uid()) AND r.client_id = recipient)
                     OR (r.client_id = (SELECT auth.uid()) AND r.coach_id  = recipient))
      OR EXISTS (SELECT 1 FROM public.coaching_calls c
                  WHERE (c.coach_id  = (SELECT auth.uid()) AND c.client_id = recipient)
                     OR (c.client_id = (SELECT auth.uid()) AND c.coach_id  = recipient))
      OR EXISTS (SELECT 1 FROM public.coach_team_members t
                  WHERE t.status = 'active'
                    AND ((t.coach_id  = (SELECT auth.uid()) AND t.member_id = recipient)
                      OR (t.member_id = (SELECT auth.uid()) AND t.coach_id  = recipient)));
$function$;
REVOKE ALL ON FUNCTION public.notify_counterparty(uuid) FROM PUBLIC, anon, authenticated;

-- F2a (I-NOT-02 arm 1): the recipient authored a post the caller has commented on.
CREATE OR REPLACE FUNCTION public.notify_arm_community(recipient uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
  SELECT EXISTS (SELECT 1 FROM public.community_posts p
                   JOIN public.post_comments pc ON pc.post_id = p.id
                  WHERE p.user_id  = recipient
                    AND pc.user_id = (SELECT auth.uid()));
$function$;
REVOKE ALL ON FUNCTION public.notify_arm_community(uuid) FROM PUBLIC, anon, authenticated;

-- F2b (I-NOT-02 arm 2): both are booked into the same class, any booking status.
CREATE OR REPLACE FUNCTION public.notify_arm_class(recipient uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
  SELECT EXISTS (SELECT 1 FROM public.class_bookings cb_self
                   JOIN public.class_bookings cb_other
                     ON cb_other.class_id = cb_self.class_id
                  WHERE cb_self.user_id  = (SELECT auth.uid())
                    AND cb_other.user_id = recipient);
$function$;
REVOKE ALL ON FUNCTION public.notify_arm_class(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.may_notify(recipient uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
  SELECT (SELECT auth.uid()) IS NULL
      OR recipient = (SELECT auth.uid())
      -- The coaching-tie arms are written INLINE, verbatim from 134, rather than through
      -- notify_counterparty(): the SEC-W1 guard (team_membership_lifecycle_guard_test.dart)
      -- proves D1(ii) -- only an ACTIVE team membership opens a channel -- against the body of
      -- the may_notify definition in force. notify_counterparty() carries the same three arms
      -- for the member-insert trigger; keep the two in step.
      OR EXISTS (SELECT 1 FROM public.coach_client_relationships r
                  WHERE (r.coach_id  = (SELECT auth.uid()) AND r.client_id = recipient)
                     OR (r.client_id = (SELECT auth.uid()) AND r.coach_id  = recipient))
      OR EXISTS (SELECT 1 FROM public.coaching_calls c
                  WHERE (c.coach_id  = (SELECT auth.uid()) AND c.client_id = recipient)
                     OR (c.client_id = (SELECT auth.uid()) AND c.coach_id  = recipient))
      -- WAVE 1 (D1(ii)): only an ACTIVE membership creates a notify channel.
      OR EXISTS (SELECT 1 FROM public.coach_team_members t
                  WHERE t.status = 'active'
                    AND ((t.coach_id  = (SELECT auth.uid()) AND t.member_id = recipient)
                      OR (t.member_id = (SELECT auth.uid()) AND t.coach_id  = recipient)))
      -- Any shared conversation (118). Unused by every app flow; the cplus-run v6 draft
      -- removes it (review E E2). Kept here so this migration changes no truth value.
      OR public.shares_conversation_with(recipient)
      OR (public.notify_policy('community_comment') AND public.notify_arm_community(recipient))
      OR (public.notify_policy('class_booking')     AND public.notify_arm_class(recipient));
$function$;
REVOKE ALL ON FUNCTION public.may_notify(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.may_notify(uuid) TO authenticated;

COMMENT ON FUNCTION public.may_notify(uuid) IS
  'True when the caller has an existing tie with the recipient: notify_counterparty() '
  '(relationship row, call, active team membership), a shared conversation, or -- each behind '
  'its notify_policy() switch -- a commented post (F2a) or a shared class (F2b). Gates a '
  'member''s direct notification insert (118 F-03; arms from 129/132; restated from named arms '
  'by 209, truth table unchanged). An allowlist: never widen it to true.';

-- ---------------------------------------------------------------------------
-- 4. Server-side text for a member's direct insert to somebody else (N-1).
-- ---------------------------------------------------------------------------
-- Coach voice needs a REAL relationship: active, started by the client (its request being
-- answered), or activated once (activated_by is pinned by trg_relationship_activated_by, 193).
-- A pending row a coach made to anyone -- no app flow makes one -- and a suspended row do not
-- count (the PROV-MAY-NOTIFY-REL predicate: review C F5, review F F9). Ex-coaches keep the voice,
-- as they keep may_notify today: that lifetime is owner decision F10 (the v6 draft's window).
CREATE OR REPLACE FUNCTION public.notify_real_coach_of(recipient uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
  SELECT EXISTS (SELECT 1 FROM public.coach_client_relationships r
                  WHERE r.coach_id = (SELECT auth.uid()) AND r.client_id = recipient
                    AND r.status IS DISTINCT FROM 'suspended'
                    AND (r.status = 'active' OR r.initiated_by = 'client'
                         OR r.activated_by IS NOT NULL));
$function$;
REVOKE ALL ON FUNCTION public.notify_real_coach_of(uuid) FROM PUBLIC, anon, authenticated;

-- The 14 types the app sends (apps/mobile/lib; the harness cross-checks the list against the
-- Dart source). Each states a relationship; that relationship must exist:
--   coach voice  -> the caller has a REAL relationship row as the recipient's COACH (below)
--   client voice -> the caller has a relationship row as the recipient's CLIENT
--   booked       -> the caller has a call with the recipient as its coach
--   cancelled    -> either side of a call or relationship; the side picks the text
--   community    -> the caller commented on a post of the recipient's, and F2a is ON
-- Who may be notified at all is still may_notify()'s decision (the INSERT policy).
CREATE OR REPLACE FUNCTION public.notification_member_template(
  p_type text, p_recipient uuid, p_body text,
  OUT title text, OUT body text, OUT data jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid    uuid := (SELECT auth.uid());
  v_name   text;
  v_coach  boolean;   -- a relationship row: caller coaches recipient
  v_client boolean;   -- a relationship row: recipient coaches caller
  v_voice  text;
  v_n      int;
  v_kind   text;
  coach_cancel  constant text := 'Your coach had to cancel a scheduled session. You can rebook any time.';
  client_cancel constant text := 'A client cancelled their scheduled session.';
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'notification: a signed-in sender is required' USING ERRCODE = '42501';
  END IF;
  SELECT nullif(trim(coalesce(p.first_name, '') || ' ' || coalesce(p.last_name, '')), '')
    INTO v_name FROM public.user_profiles p WHERE p.id = v_uid;
  v_coach  := public.notify_real_coach_of(p_recipient);
  v_client := EXISTS (SELECT 1 FROM public.coach_client_relationships r
                       WHERE r.client_id = v_uid AND r.coach_id = p_recipient);
  data := NULL;

  CASE p_type
    -- client voice ---------------------------------------------------------------
    WHEN 'coach_request' THEN
      v_voice := 'client'; title := 'New Coaching Request';
      body := 'A new client is requesting you as their coach.';
      data := jsonb_build_object('client_id', v_uid);
    WHEN 'new_client' THEN
      v_voice := 'client'; title := 'New Client Added';
      body := 'A new client has selected you as their coach.';
      data := jsonb_build_object('client_id', v_uid);
    WHEN 'coaching_ended' THEN
      v_voice := 'ended'; title := 'A client ended coaching';
      body := coalesce(v_name, 'A client') || ' has stopped working with you.';
      data := jsonb_build_object('client_id', v_uid);
    WHEN 'workout_feedback' THEN
      v_voice := 'client'; title := 'Workout Feedback Received';
      SELECT f.rating INTO v_n FROM public.workout_feedback f
       WHERE f.user_id = v_uid AND f.coach_id = p_recipient
       ORDER BY f.created_at DESC NULLS LAST LIMIT 1;
      body := CASE WHEN v_n BETWEEN 1 AND 5
                   THEN 'A client rated their workout ' || v_n || '/5 — tap to view.'
                   ELSE 'A client rated their workout — tap to view.' END;
    WHEN 'session_booked' THEN
      v_voice := 'booked'; title := 'New session booked';
      SELECT c.call_type INTO v_kind FROM public.coaching_calls c
       WHERE c.client_id = v_uid AND c.coach_id = p_recipient
       ORDER BY c.created_at DESC NULLS LAST LIMIT 1;
      -- Phase 5 (R2-2): call_type is the member's to write; only the types the app offers
      -- (booking_screen.dart _typeLabel) are named, anything else is "a coaching session".
      body := coalesce(v_name, 'A client') || ' booked a '
              || CASE coalesce(v_kind, 'check_in')
                   WHEN 'check_in'         THEN 'check in'
                   WHEN 'consultation'     THEN 'consultation'
                   WHEN 'nutrition_review' THEN 'nutrition review'
                   ELSE 'coaching' END || ' session.';
      data := jsonb_build_object('client_id', v_uid);
    WHEN 'session_cancelled' THEN
      v_voice := 'cancelled'; title := 'Session cancelled';
    -- coach voice ----------------------------------------------------------------
    WHEN 'request_approved' THEN
      v_voice := 'coach'; title := 'Coach Request Approved';
      body := 'Your coach has accepted your request. You can now start working together!';
    WHEN 'request_declined' THEN
      v_voice := 'coach'; title := 'Coach Request Update';
      body := 'Your coaching request was not accepted. Browse other coaches to find your match.';
    WHEN 'program_assigned' THEN
      v_voice := 'coach'; title := 'New Workout Program';
      body := 'Your coach has assigned you a new workout program. Check your training tab!';
    WHEN 'nutrition_assigned' THEN
      v_voice := 'coach'; title := 'Nutrition Plan Updated';
      body := 'Your coach has set your nutrition targets. Check your nutrition tab!';
    WHEN 'habits_assigned' THEN
      v_voice := 'coach'; title := 'Habits Assigned';
      body := 'Your coach has set your daily habit targets. Start tracking today!';
    WHEN 'coach_video' THEN
      v_voice := 'coach'; title := 'New video from your coach!';
      body := 'Your coach recorded a personal video response for you. Tap to watch.';
    WHEN 'checkin' THEN
      v_voice := 'coach'; title := 'Coach Feedback Ready';
      body := regexp_replace('Coach ' || coalesce(v_name, ''), '\s+', ' ', 'g');
      body := trim(body) || ' reviewed your check-in and left feedback.';
    -- community ------------------------------------------------------------------
    WHEN 'community' THEN
      v_voice := 'community'; title := 'New Comment';
      body := 'Someone commented on your post.';
    ELSE
      RAISE EXCEPTION 'notification: type % is not one a member may send to another member', p_type
        USING ERRCODE = '42501';
  END CASE;

  IF v_voice = 'cancelled' THEN
    -- The side of the call (or relationship) the caller is on picks the text; a client body
    -- that names the coach's text is honoured only when the caller really is the coach.
    v_coach  := v_coach  OR EXISTS (SELECT 1 FROM public.coaching_calls c
                                     WHERE c.coach_id = v_uid AND c.client_id = p_recipient);
    v_client := v_client OR EXISTS (SELECT 1 FROM public.coaching_calls c
                                     WHERE c.client_id = v_uid AND c.coach_id = p_recipient);
    IF v_coach AND (NOT v_client OR p_body = coach_cancel) THEN
      body := coach_cancel;
    ELSIF v_client THEN
      body := client_cancel;
    ELSE
      RAISE EXCEPTION 'notification: % needs a call or relationship with the recipient', p_type
        USING ERRCODE = '42501';
    END IF;
  ELSIF (v_voice = 'coach'     AND NOT v_coach)
     OR (v_voice = 'client'    AND NOT v_client)
     -- Phase 5 (R2-2): "ended coaching" states a relationship that WAS active and has ended --
     -- not a request the member made and withdrew, nor one the coach rejected (was_active, below).
     OR (v_voice = 'ended'     AND NOT EXISTS (SELECT 1 FROM public.coach_client_relationships r
                                                WHERE r.client_id = v_uid AND r.coach_id = p_recipient
                                                  AND r.status = 'cancelled' AND r.was_active))
     OR (v_voice = 'booked'    AND NOT EXISTS (SELECT 1 FROM public.coaching_calls c
                                                WHERE c.client_id = v_uid AND c.coach_id = p_recipient))
     OR (v_voice = 'community' AND NOT (public.notify_policy('community_comment')
                                        AND public.notify_arm_community(p_recipient))) THEN
    RAISE EXCEPTION 'notification: % states a relationship the sender does not have with the recipient', p_type
      USING ERRCODE = '42501';
  END IF;
END
$function$;
-- Executed as the signed-in member by the INVOKER trigger below, so it must stay granted to
-- authenticated. It writes nothing and answers only about the caller's own relationships.
REVOKE ALL ON FUNCTION public.notification_member_template(text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.notification_member_template(text, uuid, text) TO authenticated;

-- SECURITY INVOKER on purpose: current_user is the role that wrote the row -- 'authenticated'
-- for a member's own insert, the definer's owner inside a trigger or insert_notification(),
-- service_role for an edge function.
CREATE OR REPLACE FUNCTION public.notifications_member_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY INVOKER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  t record;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN
    NEW.actor_id := NULL;                 -- a system path
    RETURN NEW;
  END IF;
  NEW.actor_id := (SELECT auth.uid());
  IF NEW.actor_id IS NULL THEN
    RAISE EXCEPTION 'notification: a signed-in sender is required' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := now();
  IF NEW.recipient_id = NEW.actor_id THEN
    RETURN NEW;                           -- the member's own feed
  END IF;
  NEW.read := false;
  SELECT * INTO t FROM public.notification_member_template(NEW.type, NEW.recipient_id, NEW.body);
  NEW.title := t.title;
  NEW.body  := t.body;
  NEW.data  := t.data;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.notifications_member_insert() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_notifications_member_insert ON public.notifications;
CREATE TRIGGER trg_notifications_member_insert
  BEFORE INSERT ON public.notifications
  FOR EACH ROW EXECUTE FUNCTION public.notifications_member_insert();

-- ---------------------------------------------------------------------------
-- 5. Definer triggers notify only a recipient the row is really related to.
-- ---------------------------------------------------------------------------
-- N-2: the check-in's coach must be the client's ACTIVE coach -- the one the app sends
-- (weekly_checkin_service.dart _weekBeforeWrite) and the only one RLS lets read it.
CREATE OR REPLACE FUNCTION public.trg_notify_coach_on_checkin()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_client_name text;
  v_coach_id    uuid;
BEGIN
  v_coach_id := NEW.coach_id;
  IF v_coach_id IS NULL THEN RETURN NEW; END IF;
  -- 209 (N-2): coach_id is the client's to write; only its active coach is told.
  IF NOT EXISTS (SELECT 1 FROM coach_client_relationships r
                  WHERE r.client_id = NEW.user_id AND r.coach_id = v_coach_id
                    AND r.status = 'active') THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(first_name, email, 'Your client')
  INTO v_client_name
  FROM user_profiles WHERE id = NEW.user_id;

  PERFORM insert_notification(
    v_coach_id,
    'weekly_checkins',
    v_client_name || ' submitted Week ' || COALESCE(NEW.week_number::text, '?') || ' check-in',
    'Weight: ' || COALESCE(NEW.weight_kg::text, '—') || 'kg | '
      || 'Energy: ' || COALESCE(NEW.energy_level::text, '—') || '/5 | '
      || 'Compliance: ' || COALESCE(NEW.compliance_percent::text, '—') || '%',
    jsonb_build_object('checkin_id', NEW.id, 'client_id', NEW.user_id)
  );
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_coach_on_checkin() FROM PUBLIC, anon, authenticated;

-- N-3: a review notifies only a coach the reviewer has a relationship row with (the app's one
-- review flow rates the client's own coach, home_screen.dart). The review itself is stored as
-- before -- who may review is an owner question, not decided here.
CREATE OR REPLACE FUNCTION public.trg_notify_on_coach_review()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_reviewer_name text;
BEGIN
  -- 209 (N-3): coach_id is the reviewer's to write.
  IF NOT EXISTS (SELECT 1 FROM coach_client_relationships r
                  WHERE r.client_id = NEW.client_id AND r.coach_id = NEW.coach_id) THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(first_name, email, 'A client')
  INTO v_reviewer_name FROM user_profiles WHERE id = NEW.client_id;

  PERFORM insert_notification(
    NEW.coach_id,
    'coach_request',
    NEW.rating::text || '⭐ review from ' || v_reviewer_name,
    -- Phase 5 (R2-2): the review's own text is not repeated here -- a member-written string
    -- delivered as a native notification to a coach it merely requested. The coach reads the review.
    CASE WHEN NEW.rating >= 5 THEN 'You received a 5-star review! 🌟'
         WHEN NEW.rating >= 4 THEN 'Great feedback — keep it up!'
         ELSE 'New review posted.' END,
    jsonb_build_object('review_id', NEW.id, 'rating', NEW.rating)
  );
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_on_coach_review() FROM PUBLIC, anon, authenticated;

-- N-5: "New Action Item Assigned" reaches the client only from its active coach, the service
-- role / a definer (AI), or the client itself -- whether or not 185 is applied.
CREATE OR REPLACE FUNCTION public.trg_notify_action_assigned()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
BEGIN
  -- Don't notify the client about items they created for themselves
  IF NEW.created_by = 'coach' OR NEW.created_by = 'ai' THEN
    -- 209 (N-5)
    IF (SELECT auth.uid()) IS NOT NULL
       AND NEW.client_id <> (SELECT auth.uid())
       AND NOT (NEW.coach_id = (SELECT auth.uid()) AND public.is_active_coach_of(NEW.client_id)) THEN
      RETURN NEW;
    END IF;
    PERFORM insert_notification(
      NEW.client_id,
      'today_score',
      '🔔 New Action Item Assigned',
      NEW.title,
      jsonb_build_object('action_item_id', NEW.id, 'category', NEW.category)
    );
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_action_assigned() FROM PUBLIC, anon, authenticated;

-- N-4: the completion goes to the item's coach only when that coach has a relationship row with
-- the client (any status: an ex-coach told of an item it assigned is the F10 question).
CREATE OR REPLACE FUNCTION public.trg_notify_action_completed()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_client_name text;
BEGIN
  IF NEW.status = 'completed' AND OLD.status IS DISTINCT FROM 'completed'
     AND NEW.coach_id IS NOT NULL
     -- 209 (N-4): coach_id is the client's to write on its own item.
     AND EXISTS (SELECT 1 FROM coach_client_relationships r
                  WHERE r.client_id = NEW.client_id AND r.coach_id = NEW.coach_id) THEN
    SELECT COALESCE(first_name, email, 'A client')
    INTO v_client_name FROM user_profiles WHERE id = NEW.client_id;
    PERFORM insert_notification(
      NEW.coach_id,
      'today_score',
      '✅ Action Item Completed',
      -- Phase 5 (R2-2): the title is the client's to write (its own items, and any item it may
      -- update), so it is not repeated to the coach; the item id travels in data.
      v_client_name || ' completed an action item.',
      jsonb_build_object('action_item_id', NEW.id)
    );
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_action_completed() FROM PUBLIC, anon, authenticated;

-- F2c isolated: joining a challenge notifies its coach (today, from anyone).
CREATE OR REPLACE FUNCTION public.trg_notify_on_challenge_join()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_coach_id      uuid;
  v_challenge_name text;
  v_joiner_name   text;
BEGIN
  SELECT coach_id, title INTO v_coach_id, v_challenge_name
  FROM challenges WHERE id = NEW.challenge_id;

  IF v_coach_id IS NULL OR v_coach_id = NEW.user_id THEN RETURN NEW; END IF;
  -- 209: F2c switch (owner decision). Off = only a joiner with a coaching tie is announced.
  IF NOT public.notify_policy('challenge_join')
     AND (SELECT auth.uid()) IS NOT NULL
     AND NOT public.notify_counterparty(v_coach_id) THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(first_name, email, 'Someone')
  INTO v_joiner_name FROM user_profiles WHERE id = NEW.user_id;

  PERFORM insert_notification(
    v_coach_id,
    'challenges',
    v_joiner_name || ' joined a challenge',
    v_joiner_name || ' is now competing in "' || COALESCE(v_challenge_name, 'your challenge') || '".',
    jsonb_build_object('challenge_id', NEW.challenge_id, 'user_id', NEW.user_id)
  );
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_on_challenge_join() FROM PUBLIC, anon, authenticated;

-- N-6 + F3 isolated: only a participant's message notifies, and only its counterpart.
CREATE OR REPLACE FUNCTION public.trg_notify_on_message()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_recipient_id uuid;
  v_sender_name  text;
BEGIN
  -- The OTHER participant -- none when the sender is not in the conversation (209, N-6).
  SELECT CASE
    WHEN participant_1 = NEW.sender_id THEN participant_2
    WHEN participant_2 = NEW.sender_id THEN participant_1
  END INTO v_recipient_id
  FROM conversations
  WHERE id = NEW.conversation_id;

  IF v_recipient_id IS NULL OR v_recipient_id = NEW.sender_id THEN
    RETURN NEW;
  END IF;
  -- 209: F3 switch (owner decision). Off = a DM notifies only a recipient with a coaching tie.
  IF NOT public.notify_policy('direct_message_stranger')
     AND (SELECT auth.uid()) IS NOT NULL
     AND NOT public.notify_counterparty(v_recipient_id) THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(first_name || ' ' || last_name, email, 'Someone')
  INTO v_sender_name
  FROM user_profiles WHERE id = NEW.sender_id;

  PERFORM insert_notification(
    v_recipient_id,
    'message',
    'New message from ' || v_sender_name,
    LEFT(NEW.content, 120),
    jsonb_build_object('conversation_id', NEW.conversation_id, 'sender_id', NEW.sender_id)
  );
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_on_message() FROM PUBLIC, anon, authenticated;

-- N-7 (review F F1, carried from the PROV-MAY-NOTIFY-REL v5 draft): who a call is between is
-- fixed once it exists. coaching_calls' FOR ALL policies have no separate WITH CHECK and the 195
-- access guard is BEFORE INSERT only, so a client re-pointed its own call at ANY user and then
-- sent it "<its display name> booked a session" -- a free-text channel to anyone, since the name
-- is the client's to choose. The app only ever updates a call's status.
-- DELIBERATE BACKSTOP (integration review 5, F3): migration 206 (coaching_calls_parties) enforces
-- the same rule and, sorting first by trigger name, answers before this one on a build that has
-- both. This trigger is kept so 209 stays safe if it is applied before or without 205-207 (an
-- owner ordering choice). Its mutants are killed only on a build WITHOUT 206 (QAX_SKIP=206).
CREATE OR REPLACE FUNCTION public.coaching_calls_parties_fixed()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF (SELECT auth.uid()) IS NOT NULL
     AND (NEW.coach_id IS DISTINCT FROM OLD.coach_id OR NEW.client_id IS DISTINCT FROM OLD.client_id) THEN
    RAISE EXCEPTION 'coaching_calls: the coach and client of a call cannot be changed'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.coaching_calls_parties_fixed() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_coaching_calls_parties_fixed ON public.coaching_calls;
CREATE TRIGGER trg_coaching_calls_parties_fixed
  BEFORE UPDATE OF coach_id, client_id ON public.coaching_calls
  FOR EACH ROW EXECUTE FUNCTION public.coaching_calls_parties_fixed();

-- N-6: a member writes only into a conversation it is part of. RESTRICTIVE, so it narrows
-- "authenticated can send messages" (sender_id = auth.uid()) without replacing it.
DROP POLICY IF EXISTS "message goes into the sender's own conversation" ON public.messages;
CREATE POLICY "message goes into the sender's own conversation"
  ON public.messages AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM public.conversations c
                       WHERE c.id = messages.conversation_id
                         AND ((SELECT auth.uid()) = c.participant_1
                           OR (SELECT auth.uid()) = c.participant_2)));

-- ---------------------------------------------------------------------------
-- 6. Phase 5 hardening (independent review R2, 2026-12-03): R2-2 and R2-3.
-- ---------------------------------------------------------------------------
-- R2-2. N-3/N-4 closed the recipient side, but a member can still REACH a coach -- a pending
-- request (or, under OD-13, a self-activated row) is enough -- and four coach-bound texts carried
-- its own free text: the review (80 chars), the completed action item's title (unbounded), the
-- finished workout's workout_name and the PR's exercise_name. Each now says what happened in
-- server words; the ids travel in data. Above, session_booked names only a known call type and
-- coaching_ended needs a relationship that WAS active. Display names still appear (an open owner
-- question, REPORT_NOTIFY section 4) and are not changed here.

-- "Was this relationship ever active?" -- server-owned, so a request the member withdrew or one
-- the coach rejected cannot pass for an ended coaching. Rows active (or suspended, a state the
-- platform sets on an active row) when this applies, or activated since 193 (activated_by), are
-- marked; a row that ended before this applies keeps false, which only matters for a "coaching
-- ended" notice about an end that has already happened.
ALTER TABLE public.coach_client_relationships
  ADD COLUMN IF NOT EXISTS was_active boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.coach_client_relationships.was_active IS
  'Migration 209 (Phase 5, R2-2): true once this row has been active. Server-owned '
  '(trg_relationship_was_active); read by the "coaching_ended" notification template.';
-- (the pin below is dropped first, so a re-run of this file backfills too)
DROP TRIGGER IF EXISTS trg_relationship_was_active ON public.coach_client_relationships;
UPDATE public.coach_client_relationships
   SET was_active = true
 WHERE NOT was_active
   AND (status IN ('active', 'suspended') OR activated_by IS NOT NULL);

CREATE OR REPLACE FUNCTION public.relationship_was_active()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY INVOKER
 SET search_path = public, pg_temp
AS $function$
BEGIN
  -- Nobody chooses it: it becomes true when the row is (or becomes) active and never goes back.
  IF TG_OP = 'INSERT' THEN
    NEW.was_active := (NEW.status = 'active');
  ELSE
    NEW.was_active := OLD.was_active OR NEW.status = 'active';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.relationship_was_active() FROM PUBLIC, anon, authenticated;
-- Named to sort after every other BEFORE trigger on the table, so it sees the final status.
CREATE TRIGGER trg_relationship_was_active
  BEFORE INSERT OR UPDATE ON public.coach_client_relationships
  FOR EACH ROW EXECUTE FUNCTION public.relationship_was_active();

-- The finished-workout notice to the coach: no workout_name (the member's own notice keeps it).
-- Body otherwise as in force (026, search_path pinned by 129's sweep).
CREATE OR REPLACE FUNCTION public.trg_notify_on_workout_complete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
DECLARE
  v_coach_id uuid;
  v_name     text;
BEGIN
  IF (NEW.status = 'completed' AND (OLD.status IS DISTINCT FROM 'completed')) THEN
    -- 1. Notify the client (existing behaviour).
    PERFORM insert_notification(
      NEW.user_id,
      'workout',
      'Workout complete! 💪',
      'Great work finishing ' || COALESCE(NEW.workout_name, 'your session') ||
        '. Keep that momentum going!',
      jsonb_build_object('session_id', NEW.id, 'duration_seconds', NEW.duration_seconds)
    );

    -- 2. Notify the client's active coach.
    SELECT coach_id INTO v_coach_id
      FROM coach_client_relationships
      WHERE client_id = NEW.user_id AND status = 'active'
      LIMIT 1;

    IF v_coach_id IS NOT NULL THEN
      SELECT TRIM(COALESCE(first_name, '') || ' ' || COALESCE(last_name, ''))
        INTO v_name FROM user_profiles WHERE id = NEW.user_id;
      PERFORM insert_notification(
        v_coach_id,
        'client_workout',
        COALESCE(NULLIF(v_name, ''), 'A client') || ' completed a workout',
        -- Phase 5 (R2-2): not NEW.workout_name, which is the member's to write.
        COALESCE(NULLIF(v_name, ''), 'Your client') || ' just finished a workout.',
        jsonb_build_object('client_id', NEW.user_id, 'session_id', NEW.id)
      );
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_notify_on_workout_complete() FROM PUBLIC, anon, authenticated;

-- The PR notice to the coach: the weight, not the exercise name (typed by the member on its own
-- set log; a global "approved" library name is not moderated text either -- G1/G2). Body
-- otherwise verbatim from 190; the member's own notice and the 2-hour de-duplication unchanged.
CREATE OR REPLACE FUNCTION public.detect_pr_on_set_log()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
declare
  v_prior numeric; v_coach uuid; v_name text; v_recent int; v_supports boolean;
begin
  if NEW.weight_kg is null or NEW.weight_kg <= 0 then return NEW; end if;
  -- Migration 190: an unconfirmed set is not a performance.
  if NEW.completed is false then return NEW; end if;
  -- Respect the exercise's PR-tracking flag (only an exact library match with
  -- the flag false suppresses PR detection).
  select supports_pr_tracking into v_supports from custom_exercises
   where lower(name) = lower(NEW.exercise_name) and visibility = 'global'
     and submission_status = 'approved' limit 1;
  if v_supports is false then return NEW; end if;
  select max(weight_kg) into v_prior from workout_set_logs
   where user_id = NEW.user_id and exercise_name = NEW.exercise_name and id <> NEW.id
     and completed is not false;               -- migration 190: confirmed sets only
  if v_prior is null or v_prior <= 0 or NEW.weight_kg <= v_prior then return NEW; end if;
  select count(*) into v_recent from notifications
   where recipient_id = NEW.user_id and type = 'pr_achieved'
     and data->>'exercise' = NEW.exercise_name and created_at > now() - interval '2 hours';
  if v_recent > 0 then return NEW; end if;
  select nullif(trim(coalesce(first_name,'') || ' ' || coalesce(last_name,'')), '') into v_name
    from user_profiles where id = NEW.user_id;
  insert into notifications (recipient_id, type, title, body, data, read)
  values (NEW.user_id, 'pr_achieved', 'New Personal Record! 🎉',
          'You hit a new PR on ' || NEW.exercise_name || ': ' ||
          trim(to_char(NEW.weight_kg, 'FM999990.0')) || ' kg.',
          jsonb_build_object('exercise', NEW.exercise_name, 'weight_kg', NEW.weight_kg), false);
  select coach_id into v_coach from coach_client_relationships
   where client_id = NEW.user_id and status = 'active'
   order by activated_at desc nulls last limit 1;
  if v_coach is not null then
    insert into notifications (recipient_id, type, title, body, data, read)
    values (v_coach, 'pr_achieved', 'Client PR 🎉',
            -- Phase 5 (R2-2): not NEW.exercise_name, which is the member's to write.
            coalesce(v_name, 'Your client') || ' hit a new PR: ' ||
            trim(to_char(NEW.weight_kg, 'FM999990.0')) || ' kg.',
            jsonb_build_object('client_id', NEW.user_id, 'exercise', NEW.exercise_name,
                               'weight_kg', NEW.weight_kg), false);
  end if;
  return NEW;
end;
$function$;
REVOKE ALL ON FUNCTION public.detect_pr_on_set_log() FROM PUBLIC, anon, authenticated;

-- R2-3. "recipients update own notifications" is USING (recipient_id = auth.uid()) over every
-- column: a recipient could rewrite actor_id, title, body, type, data and created_at -- forging the
-- attribution an abuse report (OD-33) would rely on. A signed-in member may change `read` only
-- (the app's one update: notification_service.dart / coach_dashboard_screen.dart mark-read). A
-- trigger rather than a column grant so a column added later is covered without a new grant, and
-- a refused write is an error (42501), not a silent partial update. Definers and the service role
-- are untouched (SECURITY INVOKER: current_user is the writer's role).
CREATE OR REPLACE FUNCTION public.notifications_member_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY INVOKER
 SET search_path = public, pg_temp
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon')
     AND (to_jsonb(NEW) - 'read') IS DISTINCT FROM (to_jsonb(OLD) - 'read') THEN
    RAISE EXCEPTION 'notifications: a recipient may change only "read"' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.notifications_member_update() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_notifications_member_update ON public.notifications;
CREATE TRIGGER trg_notifications_member_update
  BEFORE UPDATE ON public.notifications
  FOR EACH ROW EXECUTE FUNCTION public.notifications_member_update();

COMMIT;
