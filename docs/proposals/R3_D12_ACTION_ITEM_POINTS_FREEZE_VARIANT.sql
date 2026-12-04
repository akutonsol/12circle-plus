-- DRAFT VARIANT -- NOT A MIGRATION, NOT NUMBERED, NOT APPLIED, NOT APPROVED.
-- Owner gate R3-D12 (scoring review 3): may a client change what its action item is worth?
-- Context: migration 217 (Phase 5 hardening, review R1-2) freezes an item's coach_id, created_by,
-- client_id, title, description, category and due_date for the item's client. It deliberately does
-- NOT freeze `points`: the app's client never writes points (action_item_service.dart writes only
-- status / completed_at / proof_url / client_notes as the client), but what an item pays is a
-- scoring rule, and the owner has not decided it.
--
-- IF the owner decides "a client cannot change an item's points", ship THIS as a new migration
-- (after 217) -- it replaces 217's UPDATE trigger function in full, adding the one `points` arm.
-- Proposed default: freeze (no app path needs the write).  Alternative: leave writable and let the
-- award (score_events) read the coach-set value only.  Consequence of leaving it: a client can set
-- points = 5000 on an item before completing it (harness row AI10 records that this is still allowed).
BEGIN;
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
    RETURN NEW;
  END IF;
  IF OLD.coach_id = v_uid AND public.is_active_coach_of(OLD.client_id) THEN
    RETURN NEW;
  END IF;
  IF NEW.coach_id    IS DISTINCT FROM OLD.coach_id
  OR NEW.created_by  IS DISTINCT FROM OLD.created_by
  OR NEW.client_id   IS DISTINCT FROM OLD.client_id
  OR NEW.title       IS DISTINCT FROM OLD.title
  OR NEW.description IS DISTINCT FROM OLD.description
  OR NEW.category    IS DISTINCT FROM OLD.category
  OR NEW.due_date    IS DISTINCT FROM OLD.due_date
  OR NEW.points      IS DISTINCT FROM OLD.points   -- R3-D12 VARIANT: the only difference from 217
  THEN
    RAISE EXCEPTION 'an action item''s author, coach, wording and points are not the client''s to change'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.action_items_client_frozen() FROM PUBLIC, anon, authenticated;
COMMIT;
