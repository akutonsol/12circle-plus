-- Migration 217. An action item a client writes for itself is the client's, not a coach's.
-- (Scoring review 3, R3-D12.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["217"]. Adds one BEFORE INSERT and (Phase 5) one BEFORE UPDATE trigger on
-- public.action_items; no policy, grant or data change.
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
-- PHASE 5 HARDENING (2026-12-03, review R1-2; rows AI06-AI10 of the same harness). The INSERT rule
-- alone was bypassed by UPDATE: "client updates own action items" is FOR UPDATE USING
-- (client_id = auth.uid()) with no WITH CHECK, so a client re-pointed ANY of its items -- its own or
-- the coach-assigned ones -- at another coach (coach_id), re-attributed it (created_by 'coach'),
-- and re-worded it ("Your coach says: ...") into that coach's list.
--   THE INTENDED CLIENT WRITES (action_item_service.dart completeActionItem, reopen): status,
--   completed_at, proof_url, client_notes. Nothing else.
--   THE RULE: a BEFORE UPDATE trigger refuses (42501) a change of coach_id, created_by, client_id,
--   title, description, category or due_date when the caller is the item's client and not the
--   item's active coach. The coach's writes ("coach manages assigned action items"), the service
--   path and every other column are unchanged.
--   NOT HERE (owner, R3-D12): `points`. Whether a client may change what an item is worth is a
--   scoring rule; the frozen-points variant is drafted, NOT active, in
--   docs/proposals/R3_D12_ACTION_ITEM_POINTS_FREEZE_VARIANT.sql.
--
-- Reversible: DROP TRIGGER trg_action_items_client_own ON public.action_items;
--             DROP TRIGGER trg_action_items_client_frozen ON public.action_items;
--             DROP FUNCTION public.action_items_client_own();
--             DROP FUNCTION public.action_items_client_frozen();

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

-- Phase 5 (R1-2): what an item IS stays as its author wrote it.
CREATE OR REPLACE FUNCTION public.action_items_client_frozen()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL OR v_uid IS DISTINCT FROM OLD.client_id THEN
    RETURN NEW;                      -- service path, or not the client's write
  END IF;
  IF OLD.coach_id = v_uid AND public.is_active_coach_of(OLD.client_id) THEN
    RETURN NEW;                      -- (unreachable for a self-relationship; kept explicit)
  END IF;
  IF NEW.coach_id    IS DISTINCT FROM OLD.coach_id
  OR NEW.created_by  IS DISTINCT FROM OLD.created_by
  OR NEW.client_id   IS DISTINCT FROM OLD.client_id
  OR NEW.title       IS DISTINCT FROM OLD.title
  OR NEW.description IS DISTINCT FROM OLD.description
  OR NEW.category    IS DISTINCT FROM OLD.category
  OR NEW.due_date    IS DISTINCT FROM OLD.due_date THEN
    RAISE EXCEPTION 'an action item''s author, coach and wording are not the client''s to change'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.action_items_client_frozen() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_action_items_client_frozen ON public.action_items;
CREATE TRIGGER trg_action_items_client_frozen
  BEFORE UPDATE ON public.action_items
  FOR EACH ROW EXECUTE FUNCTION public.action_items_client_frozen();

COMMENT ON FUNCTION public.action_items_client_frozen() IS
  '217 (Phase 5, R1-2): the item''s client cannot change its coach_id, created_by, client_id, title, '
  'description, category or due_date; points are an owner decision (R3-D12).';

COMMENT ON FUNCTION public.action_items_client_own() IS
  '217: an action item a client inserts for itself is created_by client and can name only a coach '
  'it has an active relationship with.';

COMMIT;
