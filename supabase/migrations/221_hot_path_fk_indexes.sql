-- Migration 221. Indexes for the foreign keys a hot app query or an RLS predicate reads through.
-- (Phase 5 architecture review R3, findings R3-7 and the index half of R3-19.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["221"]. Indexes only: no table, column, policy, grant, function or data
-- change. No dependency beyond the tables themselves (000-219).
--
-- ── APPLY NOTE (owner / admin, before QA or production) ─────────────────────────────────────
--   Supabase runs a migration file inside one transaction, so these are plain CREATE INDEX
--   (CONCURRENTLY is not allowed in a transaction). On a populated QA/production database a plain
--   CREATE INDEX holds a SHARE lock on the table (writes wait) for the build. Recommended:
--     1. run each statement below as CREATE INDEX CONCURRENTLY IF NOT EXISTS <same name> ... out of
--        band first (outside a transaction, one at a time), then apply this migration -- every
--        statement is IF NOT EXISTS by NAME and becomes a no-op;
--     2. QA may ALREADY carry hand-made indexes on some of these columns under other names
--        (R3 could not check out-of-band indexes). IF NOT EXISTS matches by name only, so first run
--        this READ-ONLY query and skip any index whose columns are already covered:
--          select tablename, indexname, indexdef from pg_indexes
--           where schemaname = 'public' and tablename in
--             ('messages','conversations','workout_set_logs','workout_logs','weight_logs',
--              'body_measurements','progress_photo_logs','habit_logs','coaching_calls',
--              'coach_availability','workout_program_assignments','workout_programs',
--              'program_workouts','client_habits','client_nutrition_plans','coach_invites',
--              'challenges','classes','class_bookings','challenge_participants',
--              'event_registrations','community_posts','post_comments','post_reactions',
--              'community_group_members','ai_conversations','workout_feedback','goals',
--              'coach_reviews','coach_video_responses','accountability_pods',
--              'accountability_pod_members','coach_team_members','coach_team_invites',
--              'communications','weekly_feedback','payments','coach_exercise_media',
--              'stripe_checkout_ledger')
--           order by 1, 2;
--
-- ── HOW THE LIST WAS DERIVED ─────────────────────────────────────────────────────────────────
--   From the catalog at 000-219: the 84 foreign keys whose columns lead no index (the R3 query:
--   pg_constraint contype 'f' with no pg_index whose leading key columns equal conkey). Each was
--   kept only if (a) an app (apps/mobile/lib) or Edge Function query filters on it, or (b) one of
--   the table's RLS predicates compares it (so every RLS-filtered read probes it). Composite keys
--   follow the app's own ORDER BY where it has one (messages.sent_at desc, the inbox's
--   last_message_at desc, calls' scheduled_at, slots' slot_time, the PR lookup's exercise_name).
--   LEFT OUT, with the reason:
--     * reviewer/actor metadata with no read path (moderated_by, reviewed_by, created_by,
--       approved_by, granted_by, set_by, resolved_by, owner_id, authored_by, last_reviewed_by,
--       notifications.actor_id, user_profiles.assigned_coach_id (pinned NULL));
--     * messages.sender_id (read only as `neq`, which no b-tree serves);
--     * decision_traces.created_by and exercise_reviews.exercise_id (their predicates are an OR
--       with a function / a function call, which this index would not serve);
--     * package_id / service_id / payment_id / program_id / badge_id / checkin_id / session_id /
--       version_id / workout_id / program_workout_id FKs nobody filters on.
--     They still cost a sequential scan when the referenced row is DELETED (FK check); that is the
--     account-deletion path (R3-2, NEW-ERASURE), not a hot path, and is left for that decision.
--
-- ── EVIDENCE (supabase/tests/local/hot_path_indexes_221_replay.sql) ─────────────────────────
--   On a seeded loopback volume the chat page, the unread count, the inbox, the set-log reads,
--   the coach's calls and the participant-profile view plan a Seq Scan on 000-220 and an index
--   scan on 000-221; the harness asserts the plan shape, not timings.
--
-- Rollback: DROP INDEX IF EXISTS each name below (all suffixed _221).

-- messaging (messaging_service.dart stream / unread; coach_triage_provider.dart; RLS subquery)
CREATE INDEX IF NOT EXISTS messages_conversation_sent_221
  ON public.messages (conversation_id, sent_at DESC);
CREATE INDEX IF NOT EXISTS conversations_participant_1_221
  ON public.conversations (participant_1, last_message_at DESC);
CREATE INDEX IF NOT EXISTS conversations_participant_2_221
  ON public.conversations (participant_2, last_message_at DESC);

-- training history (workout_service.dart exercise names / PR lookup; coach RLS via user_id)
CREATE INDEX IF NOT EXISTS workout_set_logs_user_exercise_221
  ON public.workout_set_logs (user_id, exercise_name);
CREATE INDEX IF NOT EXISTS workout_logs_user_221            ON public.workout_logs (user_id);
CREATE INDEX IF NOT EXISTS weight_logs_user_221             ON public.weight_logs (user_id);
CREATE INDEX IF NOT EXISTS body_measurements_user_221       ON public.body_measurements (user_id);
CREATE INDEX IF NOT EXISTS progress_photo_logs_user_221     ON public.progress_photo_logs (user_id);
CREATE INDEX IF NOT EXISTS habit_logs_user_221              ON public.habit_logs (user_id);
CREATE INDEX IF NOT EXISTS workout_feedback_user_221        ON public.workout_feedback (user_id);
CREATE INDEX IF NOT EXISTS workout_feedback_coach_221       ON public.workout_feedback (coach_id);

-- calls and bookable slots (booking_screen.dart, coach_availability_screen.dart, home_screen.dart)
CREATE INDEX IF NOT EXISTS coaching_calls_coach_scheduled_221
  ON public.coaching_calls (coach_id, scheduled_at);
CREATE INDEX IF NOT EXISTS coaching_calls_client_scheduled_221
  ON public.coaching_calls (client_id, scheduled_at);
CREATE INDEX IF NOT EXISTS coach_availability_coach_slot_221
  ON public.coach_availability (coach_id, slot_time);

-- coaching programme (coach_program_service.dart, coach_ecosystem_provider.dart, RLS)
CREATE INDEX IF NOT EXISTS workout_program_assignments_client_221 ON public.workout_program_assignments (client_id);
CREATE INDEX IF NOT EXISTS workout_program_assignments_coach_221  ON public.workout_program_assignments (coach_id);
CREATE INDEX IF NOT EXISTS workout_programs_coach_221             ON public.workout_programs (coach_id);
CREATE INDEX IF NOT EXISTS program_workouts_program_221           ON public.program_workouts (program_id);
CREATE INDEX IF NOT EXISTS client_habits_client_221               ON public.client_habits (client_id);
CREATE INDEX IF NOT EXISTS client_habits_coach_221                ON public.client_habits (coach_id);
CREATE INDEX IF NOT EXISTS client_nutrition_plans_coach_221       ON public.client_nutrition_plans (coach_id);
CREATE INDEX IF NOT EXISTS goals_coach_221                        ON public.goals (coach_id);
CREATE INDEX IF NOT EXISTS coach_invites_coach_221                ON public.coach_invites (coach_id);
CREATE INDEX IF NOT EXISTS coach_video_responses_client_221       ON public.coach_video_responses (client_id);
CREATE INDEX IF NOT EXISTS coach_video_responses_coach_221        ON public.coach_video_responses (coach_id);
CREATE INDEX IF NOT EXISTS weekly_feedback_subject_221            ON public.weekly_feedback (subject_id);
CREATE INDEX IF NOT EXISTS communications_coach_221               ON public.communications (coach_id);
CREATE INDEX IF NOT EXISTS coach_reviews_client_221               ON public.coach_reviews (client_id);
CREATE INDEX IF NOT EXISTS coach_team_members_member_221          ON public.coach_team_members (member_id);
CREATE INDEX IF NOT EXISTS coach_team_invites_coach_221           ON public.coach_team_invites (coach_id);
CREATE INDEX IF NOT EXISTS coach_exercise_media_exercise_221      ON public.coach_exercise_media (exercise_id);

-- community, classes, challenges, events (live_*_service.dart, event_ticket_screen.dart, RLS)
CREATE INDEX IF NOT EXISTS community_posts_user_221           ON public.community_posts (user_id);
CREATE INDEX IF NOT EXISTS post_comments_post_221             ON public.post_comments (post_id);
CREATE INDEX IF NOT EXISTS post_comments_user_221             ON public.post_comments (user_id);
CREATE INDEX IF NOT EXISTS post_reactions_user_221            ON public.post_reactions (user_id);
CREATE INDEX IF NOT EXISTS community_group_members_user_221   ON public.community_group_members (user_id);
CREATE INDEX IF NOT EXISTS classes_coach_221                  ON public.classes (coach_id);
CREATE INDEX IF NOT EXISTS class_bookings_user_221            ON public.class_bookings (user_id);
CREATE INDEX IF NOT EXISTS challenges_coach_221               ON public.challenges (coach_id);
CREATE INDEX IF NOT EXISTS challenge_participants_user_221    ON public.challenge_participants (user_id);
CREATE INDEX IF NOT EXISTS event_registrations_user_221       ON public.event_registrations (user_id);
CREATE INDEX IF NOT EXISTS accountability_pods_coach_221      ON public.accountability_pods (coach_id);
CREATE INDEX IF NOT EXISTS accountability_pod_members_user_221 ON public.accountability_pod_members (user_id);
CREATE INDEX IF NOT EXISTS ai_conversations_user_221          ON public.ai_conversations (user_id);

-- money (coach_revenue_service.dart / RLS "coach reads payments to them"; create-checkout's
-- per-user awaiting-payment lookup on every checkout)
CREATE INDEX IF NOT EXISTS payments_coach_221                 ON public.payments (coach_id);
CREATE INDEX IF NOT EXISTS stripe_checkout_ledger_user_221    ON public.stripe_checkout_ledger (user_id);
