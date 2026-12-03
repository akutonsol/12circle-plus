-- Migration 217. An action item a client writes for itself is the client's, not a coach's.
-- (Scoring review 3, R3-D12.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["217"]. Adds one BEFORE INSERT trigger on public.action_items; no
-- policy, grant or data change.
--
-- THE DEFECT (supabase/tests/local/followups_211_217_replay.sql, rows AI01-AI03)
--   action_items' "client inserts own action items" policy is FOR INSERT WITH CHECK
--   (client_id = auth.uid()) and nothing else. So a client inserts rows with
--   created_by = 'coach' (or 'ai') and ANY coach_id -- a coach it has never worked with -- and
--   any points. The row then sits in that coach's list ("client reads own action items" SELECT
--   arm coach_id = auth.uid()) as if the coach had assigned it, and reads to the client (and the
--   item card, action_item.dart createdBy) as coach-assigned work.
--
-- THE INTENDED WRITERS (read from the code, not invented)
--   * Coach: action_item_service.dart assignActionItem inserts { client_id, coach_id: me,
--     created_by: 'coach', points, ... } -- through "coach manages assigned action items"
--     (coach_id = auth.uid() AND is_active_coach_of(client_id)). Unchanged.
--   * AI / server: service path (auth.uid() NULL). Unchanged.
--   * Client: NO app path inserts today. trg_notify_action_assigned ("Don't notify the client
--     about items they created for themselves") names the value a client's own item carries:
--     anything other than 'coach' / 'ai' -- 'client' here.
--
-- THE RULE (signed-in callers only): when the caller inserts an item for ITSELF
-- (client_id = auth.uid()) and is not inserting it as that client's active coach,
--   * created_by is set to 'client' (whatever was sent), and
--   * a coach_id other than NULL must be a coach the client has an ACTIVE relationship with
--     (coach_client_relationships, status 'active'); otherwise 42501.
-- points are NOT changed: what a self-made item is worth is a scoring rule (owner).
--
-- Reversible: DROP TRIGGER trg_action_items_client_own ON public.action_items;
--             DROP FUNCTION public.action_items_client_own();

BEGIN;

CREATE OR REPLACE FUNCTION public.action_items_client_own()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL OR NEW.client_id IS DISTINCT FROM v_uid THEN
    RETURN NEW;                      -- service path, or a coach writing for its client
  END IF;
  IF NEW.coach_id = v_uid AND public.is_active_coach_of(NEW.client_id) THEN
    RETURN NEW;                      -- (unreachable for a self-relationship; kept explicit)
  END IF;

  NEW.created_by := 'client';
  IF NEW.coach_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.coach_client_relationships r
                      WHERE r.client_id = v_uid
                        AND r.coach_id  = NEW.coach_id
                        AND r.status    = 'active') THEN
    RAISE EXCEPTION 'an action item can name only your own coach'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.action_items_client_own() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_action_items_client_own ON public.action_items;
CREATE TRIGGER trg_action_items_client_own
  BEFORE INSERT ON public.action_items
  FOR EACH ROW EXECUTE FUNCTION public.action_items_client_own();

COMMENT ON FUNCTION public.action_items_client_own() IS
  '217: an action item a client inserts for itself is created_by client and can name only a coach '
  'it has an active relationship with.';

COMMIT;
