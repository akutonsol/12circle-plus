-- PROV_OD42_V3_suspended_keeps_history.sql -- DRAFT for owner decision OD-42. NOT a migration, NOT approved.
-- Variant V3: a SUSPENDED coach (a platform action that may be lifted; reinstatement restores the same rows)
-- keeps reading the rows keyed to it, read-only; a relationship the client (or coach) ENDED gives nothing.
-- Depends on 220 (has_coached() is the hinge). Financial rows unchanged.
-- Rollback: re-run 220's CREATE OR REPLACE FUNCTION public.has_coached block.
BEGIN;
CREATE OR REPLACE FUNCTION public.has_coached(p_client uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
  SELECT p_client IS NOT NULL
     AND (p_client = (SELECT auth.uid())
          OR EXISTS (SELECT 1 FROM public.coach_client_relationships r
                      WHERE r.coach_id  = (SELECT auth.uid())
                        AND r.client_id = p_client
                        AND r.status IN ('active', 'suspended')));
$function$;
COMMENT ON FUNCTION public.has_coached(uuid) IS
  'OD-42 V3 (draft): the caller is the client, its active coach, or its suspended coach (read-only).';
REVOKE ALL ON FUNCTION public.has_coached(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_coached(uuid) TO authenticated, service_role;
COMMIT;
