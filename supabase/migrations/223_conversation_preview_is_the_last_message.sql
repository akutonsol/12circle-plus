-- Migration 223. A conversation's preview (last_message, last_message_at) is the last message
-- actually sent in it, written by the database -- not text either participant types into the row.
-- (Phase 5 hardening, 2026-12-03: review R3-17, the decision-free part, P3.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["223"]. Adds one AFTER INSERT trigger on messages and one BEFORE INSERT OR
-- UPDATE trigger on conversations; no policy, grant or data change.
-- Depends on: 001 (conversations, messages), 131 (get_or_create_conversation), 201
-- (trg_conversation_participants_locked, unchanged), 209 (the restrictive "message goes into the
-- sender's own conversation" policy, which is what makes the preview the sender's own message).
--
-- THE DEFECT (supabase/tests/local/hardening_220_223_replay.sql, rows V01-V03)
--   "participants can update conversations" is FOR UPDATE USING (participant), no column limit, and
--   the preview is written by the APP after it sends (messaging_service.dart sendMessage: a second
--   request, UPDATE conversations SET last_message = <content>, last_message_at = <device time>).
--   So either participant sets the other's inbox preview to any text and any time ("Your coach:
--   payment failed, re-enter your card at ..."), with no message behind it; a failed second request
--   leaves the preview stale; and the device clock orders the inbox.
--
-- THE RULE
--   * AFTER INSERT ON messages (SECURITY DEFINER): the conversation's last_message := the message's
--     content and last_message_at := now() (the server's time of the send).
--   * BEFORE INSERT OR UPDATE ON conversations, signed-in callers only, and only for a statement the
--     caller issued itself (pg_trigger_depth() = 1 -- the trigger above runs at depth 2):
--       INSERT: last_message := NULL, last_message_at := now() (what get_or_create_conversation
--               already writes: a new conversation has no message yet);
--       UPDATE: last_message and last_message_at keep their stored values -- SILENTLY, so the app's
--               existing preview UPDATE (messaging_service.dart sendMessage, line ~241) still
--               answers one row and reports nothing; it simply no longer decides the preview.
--   * The service path (auth.uid() NULL) is unchanged.
--   APP FOLLOW-UP (app engineer, not required for correctness): messaging_service.dart's preview
--   UPDATE (`supabase.from('conversations').update({'last_message': content, 'last_message_at':
--   now})`, ~line 241) is now redundant and may be removed.
--
-- WHAT THIS DOES NOT DECIDE: the preview is the message's full content, as the app wrote it; any
-- truncation/redaction policy is product (not raised by the review).
--
-- BEFORE APPLYING (authorized environment, read-only; does not block): none. Existing previews
-- stay until the next message in each conversation.
--
-- Reversible: DROP TRIGGER trg_messages_set_conversation_preview ON public.messages;
--             DROP TRIGGER trg_conversations_preview_server_owned ON public.conversations;
--             DROP FUNCTION public.messages_set_conversation_preview();
--             DROP FUNCTION public.conversations_preview_server_owned();
--   (and the app's own preview UPDATE then writes the preview again, as before).

BEGIN;

CREATE OR REPLACE FUNCTION public.messages_set_conversation_preview()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.conversations
     SET last_message    = NEW.content,
         last_message_at = now()
   WHERE id = NEW.conversation_id;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.conversations_preview_server_owned()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF (SELECT auth.uid()) IS NULL OR pg_trigger_depth() > 1 THEN
    RETURN NEW;                      -- the service path, or the message trigger above
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.last_message    := NULL;
    NEW.last_message_at := now();
  ELSE
    NEW.last_message    := OLD.last_message;
    NEW.last_message_at := OLD.last_message_at;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.messages_set_conversation_preview() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.conversations_preview_server_owned() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_messages_set_conversation_preview ON public.messages;
CREATE TRIGGER trg_messages_set_conversation_preview
  AFTER INSERT ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.messages_set_conversation_preview();

DROP TRIGGER IF EXISTS trg_conversations_preview_server_owned ON public.conversations;
CREATE TRIGGER trg_conversations_preview_server_owned
  BEFORE INSERT OR UPDATE ON public.conversations
  FOR EACH ROW EXECUTE FUNCTION public.conversations_preview_server_owned();

COMMENT ON FUNCTION public.messages_set_conversation_preview() IS
  'Migration 223 (R3-17): a sent message becomes its conversation''s preview (content, server time).';
COMMENT ON FUNCTION public.conversations_preview_server_owned() IS
  'Migration 223 (R3-17): a participant''s own INSERT/UPDATE of a conversation does not set its preview.';

COMMIT;
