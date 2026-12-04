-- PROV_OD42_V2_no_access.sql -- DRAFT for owner decision OD-42. NOT a migration, NOT approved.
-- Variant V2 (the register's proposed default): once a relationship is no longer ACTIVE -- the client
-- ended it, or the platform suspended the coach -- the coach reads nothing of the client's keyed rows.
-- Depends on 231 (has_coached() is the hinge every keyed read arm calls). Financial rows unchanged.
-- Rollback: re-run 231's CREATE OR REPLACE FUNCTION public.has_coached block.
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
                        AND r.status = 'active'));
$function$;
COMMENT ON FUNCTION public.has_coached(uuid) IS
  'OD-42 V2 (draft): the caller is the client, or its ACTIVE coach. Ended/suspended coaches read nothing keyed.';
REVOKE ALL ON FUNCTION public.has_coached(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_coached(uuid) TO authenticated, service_role;
COMMIT;
