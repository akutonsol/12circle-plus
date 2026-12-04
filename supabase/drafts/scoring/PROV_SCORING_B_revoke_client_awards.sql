-- PROVISIONAL "PROV-SCORING-B" -- a DRAFT, NOT a migration, NOT numbered, NOT applied. Phase 5 copy of
-- cplus-run/designs/sql/PROV_SCORING_B_revoke_client_awards.sql (unchanged in substance), built on
-- migrations 220-225 + PROV_SCORING_A_v4_award_action.sql.
--
-- Revokes the client's direct award_points / penalize_points. award_action / penalize_action (A v4,
-- SECURITY DEFINER) keep calling them as their owner, so scoring continues for builds that use A v4.
-- ORDER (OD-24): A v4 applied -> an app build calling award_action in the stores -> the owner enforces
-- the 221 minimum build at that build -> THIS. Before that, old builds lose their awards (42501, which
-- ScoreEngine reports and swallows; no user flow breaks) and, with B and no A v4, the idle penalty stops.
-- Closes for every caller: client-chosen action/key/day (S2), and every argument of the legacy contract.
-- Reversible: GRANT EXECUTE ON FUNCTION ... TO authenticated.
BEGIN;
REVOKE EXECUTE ON FUNCTION public.award_points(text, text, integer, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.penalize_points(text, text, integer, text) FROM PUBLIC, anon, authenticated;
COMMIT;
