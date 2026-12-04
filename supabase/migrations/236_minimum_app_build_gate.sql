-- Migration 236. A minimum-app-build gate the server can enforce -- OFF, with no threshold set.
-- (Phase 5 scoring workstream; OWNER_DECISION_REGISTER OD-24: "Minimum-app-version gate (none exists)
--  -- prerequisite for scoring B and any server contract change".)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under environments.qa.pending["236"].
-- Depends on: nothing but auth.uid() (the shim / Supabase auth schema). Used by 237.
--
-- THE GAP: every shipped build calls award_points / penalize_points directly. Moving scoring to a
--   server-computed contract (PROV-SCORING-A v4) and then revoking the old one (PROV-SCORING-B) needs
--   a way to stop OLD builds at a known point; today the only lever is the app stores (OD-24).
--
-- THE MECHANISM (enforcement is the OWNER's switch; this migration leaves it OFF):
--   * public.app_release_policy -- one row: enforced (false), min_supported_build (NULL). Clients
--     read it only through app_version_policy() (SECURITY DEFINER; no member table grant or
--     policy -- SEC-027); nothing but the service path writes it.
--   * public.client_app_build() -- the build number the app sends in the `x-app-build` request
--     header (PostgREST exposes request headers as `request.headers`). Digits only, else NULL.
--   * public.app_version_policy() -- what the app asks after sign-in: enforced, min_supported_build,
--     your_build, supported. The app shows its "update required" screen when supported is false.
--   * public.assert_supported_app_build() -- a scoring RPC calls this first. It raises SQLSTATE PT426
--     (PostgREST answers HTTP 426 Upgrade Required) only when enforced AND min_supported_build is set
--     AND the caller is signed in AND its build is missing or lower. Service/cron paths (no
--     auth.uid()) are never gated.
--   With enforced=false (the default) or no threshold, every function here is a no-op.
--
-- NOT A SECURITY CONTROL: the header is client-supplied, so a modified client can claim any build.
--   The gate retires OLD, UNMODIFIED builds (compatibility); authorization stays in each RPC.
-- EXECUTE is granted to authenticated only (122: no anon/PUBLIC EXECUTE): the gate matters only for
--   signed-in calls, so the app asks after sign-in.
--
-- Owner switch (service path, an authorized environment only):
--   UPDATE public.app_release_policy SET min_supported_build = <N>, enforced = true, updated_at = now();
-- Rollback: DROP FUNCTION public.assert_supported_app_build(), public.app_version_policy(),
--   public.client_app_build(); DROP TABLE public.app_release_policy (after 237's callers are reverted).

BEGIN;

CREATE TABLE IF NOT EXISTS public.app_release_policy (
  id                  boolean PRIMARY KEY DEFAULT true
                      CONSTRAINT app_release_policy_single_row CHECK (id),
  enforced            boolean NOT NULL DEFAULT false,
  min_supported_build integer
                      CONSTRAINT app_release_policy_min_build_positive
                      CHECK (min_supported_build IS NULL OR min_supported_build > 0),
  note                text,
  updated_at          timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.app_release_policy (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.app_release_policy ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.app_release_policy FROM PUBLIC, anon, authenticated;
-- re-review RR-5: an earlier candidate's blanket read policy is removed if present.
DROP POLICY IF EXISTS "signed-in apps read the release policy" ON public.app_release_policy;
-- No member grant and no member policy (Phase 5 integration, guard SEC-027 "no blanket read policy"):
-- the app reads the policy only through app_version_policy() below, which is SECURITY DEFINER.

CREATE OR REPLACE FUNCTION public.client_app_build()
RETURNS integer
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_headers text := nullif(current_setting('request.headers', true), '');
  v_build   text;
BEGIN
  IF v_headers IS NULL THEN RETURN NULL; END IF;
  BEGIN
    v_build := (v_headers::json) ->> 'x-app-build';
  EXCEPTION WHEN others THEN
    RETURN NULL;
  END;
  IF v_build IS NULL OR v_build !~ '^[0-9]{1,9}$' THEN RETURN NULL; END IF;
  RETURN v_build::integer;
END
$function$;

CREATE OR REPLACE FUNCTION public.app_version_policy()
RETURNS TABLE (enforced boolean, min_supported_build integer, your_build integer, supported boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
  SELECT p.enforced,
         p.min_supported_build,
         public.client_app_build(),
         NOT (p.enforced
              AND p.min_supported_build IS NOT NULL
              AND coalesce(public.client_app_build(), 0) < p.min_supported_build)
    FROM public.app_release_policy p
   WHERE p.id;
$function$;

CREATE OR REPLACE FUNCTION public.assert_supported_app_build()
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_policy public.app_release_policy%ROWTYPE;
  v_build  integer;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RETURN;                                   -- server, cron and service paths are never gated
  END IF;
  SELECT * INTO v_policy FROM public.app_release_policy WHERE id;
  IF NOT FOUND OR NOT v_policy.enforced OR v_policy.min_supported_build IS NULL THEN
    RETURN;                                   -- OFF (the default), or no threshold chosen
  END IF;
  v_build := public.client_app_build();
  IF v_build IS NULL OR v_build < v_policy.min_supported_build THEN
    RAISE EXCEPTION 'app_update_required'
      USING ERRCODE = 'PT426',
            DETAIL  = format('minimum supported build %s; this app sent %s',
                             v_policy.min_supported_build, coalesce(v_build::text, 'none')),
            HINT    = 'Update the app to keep scoring.';
  END IF;
END
$function$;

REVOKE ALL ON FUNCTION public.client_app_build()           FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.assert_supported_app_build() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.app_version_policy()         FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.client_app_build()   TO authenticated;
GRANT EXECUTE ON FUNCTION public.app_version_policy() TO authenticated;

COMMENT ON TABLE public.app_release_policy IS
  '236: the minimum app build the server accepts for gated RPCs. OFF by default (enforced=false, '
  'min_supported_build NULL). The owner turns it on; the x-app-build header is client-supplied, so this '
  'retires old builds, it does not authenticate them.';

COMMIT;
