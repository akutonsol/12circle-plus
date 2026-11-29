-- Migration 201. A conversation's participants cannot be changed by a signed-in
-- user. (C14-MIG-01, R1-A; owner approval Z1, 2026-11-28: "I approve R1-A, the
-- conversation participant lock, as migration 199 or above. Author the
-- migration, replay it locally, create a PR, and run CI. Do not apply it to QA
-- until I review the PR and explicitly approve the QA application.")
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["201"]. Numbered 201 because 196-200 are authored on
-- open branches (#161, #167, #168, #169); it is stacked on #169's head so the
-- sequence stays contiguous. It does not depend on 196-200 (none of them touches
-- conversations or messages) and can be renumbered only before it is applied.
--
-- THE DEFECT (supabase/tests/local/conversation_participants_201_replay.sql)
--   003 gives conversations one UPDATE policy,
--     "participants can update conversations"
--       USING (participant_1 = auth.uid() OR participant_2 = auth.uid())
--   with no WITH CHECK and no column restriction. Postgres reuses USING as the
--   check, so a participant may rewrite participant_1 / participant_2 to anyone,
--   provided they stay in one of the two slots. Re-pointing an A<->B thread to
--   A<->C hands C the whole history (the messages SELECT policy follows the
--   conversation's participants) and its chat media (130's storage policies
--   key on the conversation's participants). The only limit is 131's unique
--   least/greatest pair index: C must not already share a conversation with A.
--
-- THE RULE
--   * participant_1 and participant_2 never change for an authenticated caller.
--     An UPDATE that changes either is refused with 42501, and nothing is written.
--   * Everything else on the row is unchanged: last_message / last_message_at
--     (the app's preview update, messaging_service.dart) and any other column.
--   * Creating a conversation is untouched: get_or_create_conversation (131) and
--     the INSERT policy only INSERT, and this is a BEFORE UPDATE trigger.
--   * The service path (no auth.uid(): service_role, migrations, operators) is
--     unchanged, so an operator can still repair a row.
--   It does NOT address the messages INSERT participant check (R1-B) or message
--   authorship (R1-C); those are separate, unapproved changes.
--
-- WHY A TRIGGER, NOT A POLICY: a policy cannot compare OLD and NEW. A column
-- privilege cannot express it either while `authenticated` holds the table-level
-- UPDATE grant (a column REVOKE does nothing then); the trigger states the rule
-- in one place and names the refusal. It is a plain BEFORE UPDATE trigger (not
-- UPDATE OF ...) so a change made to NEW.participant_* by any other BEFORE
-- trigger is still seen.
--
-- NOT CLOSED HERE (outside the approved scope): a participant can still move
-- messages between its own conversations (messages UPDATE, 003:96-104, USING
-- only) — that is the message-authorship change (R1-C), not this one.
--
-- Posture: SECURITY INVOKER (it needs no privilege of its own), search_path
-- pinned, EXECUTE revoked from PUBLIC / anon / authenticated (a trigger function
-- is never called directly; the trigger still fires for every caller).
--
-- Reversible:
--   DROP TRIGGER IF EXISTS trg_conversation_participants_locked ON public.conversations;
--   DROP FUNCTION IF EXISTS public.enforce_conversation_participants_locked();

BEGIN;

CREATE OR REPLACE FUNCTION public.enforce_conversation_participants_locked()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- The service path (no signed-in user) is not restricted here.
  IF (SELECT auth.uid()) IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.participant_1 IS DISTINCT FROM OLD.participant_1
     OR NEW.participant_2 IS DISTINCT FROM OLD.participant_2 THEN
    RAISE EXCEPTION 'conversations: participants cannot be changed'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_conversation_participants_locked() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.enforce_conversation_participants_locked() FROM anon, authenticated;

DROP TRIGGER IF EXISTS trg_conversation_participants_locked ON public.conversations;
CREATE TRIGGER trg_conversation_participants_locked
  BEFORE UPDATE ON public.conversations
  FOR EACH ROW EXECUTE FUNCTION public.enforce_conversation_participants_locked();

COMMENT ON FUNCTION public.enforce_conversation_participants_locked() IS
  'C14-MIG-01 / R1-A (migration 201): a signed-in caller cannot change a conversation''s participants; the service path is unchanged.';

COMMIT;
