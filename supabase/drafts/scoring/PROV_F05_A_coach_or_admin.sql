-- PROVISIONAL "PROV-F05-A" -- NOT a migration, NOT numbered, NOT applied. Scoring-integrity run 2026-12-03
-- (core/REPORT_SCORING.md, P4 finding F05 / P4-02). OWNER DECISION F05 IS NOT MADE: this is ONE of three
-- variants (A coach-or-admin, B admin-only, C server-only). Tests: p5_f05_replay.sql -v variant=A.
--
-- DEFECT (000-207): "coaches manage challenges" FOR ALL USING (coach_id = auth.uid()) has no role check
-- and no WITH CHECK, so ANY member inserts challenges with itself as coach_id. They are readable by every
-- account ("all read challenges" USING true), the app lists every status='active' challenge
-- (live_challenge_service.getActiveChallenges), and joining one pays challenge_join (+25) and, under the
-- PROV-SCORING-A draft, challenge_complete (+100, participation only). P4 F05: 3 created -> 500 points.
-- No app path creates a challenge (LiveChallengeService.createChallenge has zero callers; QA workstream H).
--
-- VARIANT A: only an account whose profile role is 'coach' (is_coach_profile) or 'admin' (is_admin) may
-- write a challenge, and only as its own coach_id. Rows a member created earlier stay readable and
-- deletable by it (USING unchanged), but it can no longer UPDATE them (WITH CHECK applies to the new row).
-- Consequence: matches the policy's name and createChallenge's shape (coach_id = me); any coach can
-- publish a challenge every member sees and can join (still +25 per join under A; caps are R-RM3-01 b).
-- Reversible: ALTER POLICY ... WITH CHECK (coach_id = auth.uid()) (or drop the WITH CHECK).
BEGIN;
ALTER POLICY "coaches manage challenges" ON public.challenges
  USING (coach_id = (SELECT auth.uid()))
  WITH CHECK (coach_id = (SELECT auth.uid())
              AND (public.is_coach_profile((SELECT auth.uid())) OR public.is_admin()));
COMMIT;
