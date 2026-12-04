-- Migration 235. The score tables are written only by the server.
-- (Phase 5 scoring workstream; P4-17 / SCORING_VERIFICATION_P4 X04; defence in depth for REVIEW_3 D1.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["235"].
-- Depends on: 035 (score tables), 116/117 (their read policies). No function, policy or data change.
--
-- THE DEFECT (supabase/tests/local/scoring_integrity_235_240_replay.sql, rows S01 and S04)
--   score_events, score_cycles, user_scores, user_badges and badges are derived, server-written
--   tables: every write is award_points / penalize_points (SECURITY DEFINER, as the owner). RLS has
--   no write policy on any of them, so a client INSERT/UPDATE/DELETE is already refused -- but the
--   platform's default privileges still GRANT INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER and
--   REFERENCES on them to anon and authenticated. RLS does not govern TRUNCATE: a signed-in member
--   with a direct database session (not via PostgREST) empties every member's scores and badges.
--
-- THE FIX: revoke every client write privilege on the five tables. SELECT is untouched, so every
--   reader (the app's score screen, coach views, leaderboards) is unchanged. The definer functions
--   write as their owner and are unaffected; service_role is unaffected.
--
-- Decision-free: no scoring value, rule or visibility changes.
-- Rollback: GRANT INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER, REFERENCES ON <the five tables>
--   TO anon, authenticated (re-opens the TRUNCATE path; RLS still refuses the rest).

BEGIN;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER, REFERENCES
  ON TABLE public.score_events, public.score_cycles, public.user_scores, public.user_badges, public.badges
  FROM PUBLIC, anon, authenticated;

COMMIT;
