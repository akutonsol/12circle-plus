-- Migration 233. Community member safety: report, block, delete own content (OD-33 / D-APP-3).
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["233"]. Owner gate: OD-33 (App Store guideline 1.2 needs report +
-- block for user-generated content). Every POLICY value below is a neutral mechanism or a
-- clearly-labelled DRAFT; none is an owner decision taken here.
--
-- DEPENDS ON (by number): 001 (community_posts, post_comments, post_reactions, notifications),
-- 156 (admin_can and the Admin layer's Community read arms), 170 (moderation_state,
-- content_reports, admin_moderate_content), 209 (notifications.actor_id, set server-side by
-- trg_notifications_member_insert). 233 refuses to apply without 170 and 209.
--
-- WHAT IT CHANGES
--   1. Server-owned columns. A member's own posts/comments are "users manage own ..." FOR ALL
--      (001), so before 233 an author could UPDATE moderation_state back to 'visible' (undo a
--      moderator's hide), forge moderated_by/moderated_at, or INSERT a pre-moderated row.
--      A BEFORE INSERT/UPDATE trigger now refuses any member write to moderation_state,
--      moderated_by, moderated_at, moderation_reason or deleted_at (and a comment's post_id).
--      Definer RPCs and the service path are unaffected (current_user is not a member role).
--   2. Delete own content. deleted_at on posts and comments; delete_own_community_content()
--      is the author's path. THE DEFAULT IS SOFT DELETE: the row stays, hidden from every
--      member (the author included) and readable by the Admin layer (Community/view), so
--      nothing the owner may need for a report, an appeal or a legal request is lost.
--      RETENTION IS AN OWNER DECISION (NEW-MOD-RETENTION). The switch is ONE LINE:
--      community_delete_mode() returns 'soft'; make it return 'hard' and the RPC deletes the
--      row (comments and reactions cascade, 001) and members' direct DELETEs work again.
--      While it is 'soft', a member's direct DELETE of a post/comment is refused (RESTRICTIVE),
--      so a hard delete cannot be done around the RPC -- that is what makes soft the default.
--   3. Block. community_blocks(blocker_id, blocked_id) is the blocker's own: insert, read and
--      remove only their own rows; the blocked member cannot read that they were blocked.
--      RESTRICTIVE read policies hide a blocked author's posts and comments from the blocker,
--      and hide 'community' notifications whose actor the recipient blocked. SCOPE IS THE
--      COMMUNITY ONLY, deliberately: coaching data, coaching notifications and direct messages
--      are NOT filtered -- a coach-client relationship is never silently broken by a block.
--      Whether a block should reach further, be mutual, or be told to the blocked member are
--      owner decisions (NEW-MOD-BLOCK-SCOPE, NEW-MOD-BLOCK-NOTICE).
--   4. Content follows its post. A comment is readable only while its post is readable to the
--      caller, and a member can comment on / react to only a post they can read. So a hidden,
--      deleted or blocked post takes its thread with it, and the feed's comment counts (which
--      the app computes from the rows it can read) stay consistent.
--   5. Reports (170's content_reports, extended -- the queue is still resolved_at IS NULL):
--      * target_type gains 'user' (report a member);
--      * the open-report uniqueness is now "one OPEN report per reporter per target" (it was
--        once ever: after a dismissal, an edited post could never be re-reported by the same
--        member). Filing twice while one is open is idempotent via report_community_content();
--      * a BEFORE INSERT trigger: the target must exist (and not be author-deleted); a member
--        cannot report their own content or themselves; a report is filed OPEN (resolved_* /
--        resolution / resolution_note must be empty); reason is trimmed and capped (1000
--        chars); the target's author and a text snapshot are recorded for the moderator, so
--        an author editing or deleting the post afterwards does not erase the evidence;
--      * reason_code (optional) references content_report_reasons. CAP-1-REASON is the owner's
--        (V5 §159: inventing categories was refused). The table is seeded with a DRAFT list
--        that is INACTIVE (active = false): members see no categories and the app offers free
--        text only, exactly as 170 does, until the owner activates or replaces the list by data;
--      * members can no longer read resolved_by, resolution, resolution_note or the snapshot
--        of their own report (column grants): whether a reporter is told the outcome is an
--        owner decision (NEW-MOD-REPORTER-FEEDBACK). INSERT is granted on the five columns a
--        member supplies only.
--      * No rate limit: the value is an owner decision (NEW-MOD-RATE-LIMIT); per-target
--        inflation is already prevented by the open-report uniqueness.
--
-- NOT CHANGED: 170's "moderated content is hidden" (the author still sees their own hidden
-- post -- CAP-1-1), the Admin layer's read arms (156), 209's notification templates, any
-- coaching, messaging or SEC-R3 object.
--
-- ROLLBACK (no data is rewritten by 233; rows it adds can be kept or dropped):
--   DROP FUNCTION public.report_community_content(text, uuid, text, text);
--   DROP FUNCTION public.delete_own_community_content(text, uuid);
--   DROP TRIGGER trg_content_reports_file ON public.content_reports; DROP FUNCTION public.content_reports_file();
--   DROP TRIGGER trg_community_content_guard ON public.community_posts / public.post_comments;
--   DROP FUNCTION public.community_content_guard();
--   DROP POLICY "deleted content is gone" / "blocked authors are not shown" / "comments follow
--     their post" / "comment on a readable post" / "react to a readable post" / "direct delete
--     only in hard-delete mode" / "community notifications from a blocked member are not shown";
--   DROP TABLE public.community_blocks; restore content_reports grants (SELECT, INSERT) and the
--   UNIQUE (reporter_id, target_type, target_id) constraint (only if no reporter has two rows).

BEGIN;

DO $pre$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = 'public.community_posts'::regclass
                    AND attname = 'moderation_state' AND NOT attisdropped)
     OR to_regclass('public.content_reports') IS NULL
     OR to_regprocedure('public.admin_moderate_content(text,uuid,text,text)') IS NULL THEN
    RAISE EXCEPTION '233 requires migration 170 (moderation_state, content_reports, admin_moderate_content)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = 'public.notifications'::regclass
                    AND attname = 'actor_id' AND NOT attisdropped) THEN
    RAISE EXCEPTION '233 requires migration 209 (notifications.actor_id)';
  END IF;
END
$pre$;

-- ── 1 · the delete-mode switch (NEW-MOD-RETENTION) ──────────────────────────────────────────
-- THE ONE LINE: 'soft' (default, loses nothing) or 'hard' (the row is deleted).
CREATE OR REPLACE FUNCTION public.community_delete_mode()
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$ SELECT 'soft'::text $$;

REVOKE ALL ON FUNCTION public.community_delete_mode() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.community_delete_mode() TO authenticated;

COMMENT ON FUNCTION public.community_delete_mode() IS
  '233 · NEW-MOD-RETENTION switch. ''soft'' (default): an author''s delete sets deleted_at and '
  'the row stays readable to the Admin layer only. ''hard'': the row is deleted. One line.';

-- ── 2 · deleted_at ───────────────────────────────────────────────────────────────────────────
ALTER TABLE public.community_posts ADD COLUMN IF NOT EXISTS deleted_at timestamptz;
ALTER TABLE public.post_comments   ADD COLUMN IF NOT EXISTS deleted_at timestamptz;

-- ── 3 · community_blocks ─────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.community_blocks (
  blocker_id uuid NOT NULL REFERENCES public.user_profiles(id) ON DELETE CASCADE,
  blocked_id uuid NOT NULL REFERENCES public.user_profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (blocker_id, blocked_id),
  CONSTRAINT community_blocks_not_self CHECK (blocker_id <> blocked_id)
);

COMMENT ON TABLE public.community_blocks IS
  '233 · a member''s own community block list. Hides the blocked member''s posts, comments and '
  '''community'' notifications from the blocker. COMMUNITY ONLY: coaching, coaching '
  'notifications and messages are not filtered (NEW-MOD-BLOCK-SCOPE). The blocked member '
  'cannot read this table and is not told (NEW-MOD-BLOCK-NOTICE).';

ALTER TABLE public.community_blocks ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "members read their own blocks" ON public.community_blocks;
CREATE POLICY "members read their own blocks" ON public.community_blocks
  FOR SELECT TO authenticated USING (blocker_id = (SELECT auth.uid()));
DROP POLICY IF EXISTS "members block as themselves" ON public.community_blocks;
CREATE POLICY "members block as themselves" ON public.community_blocks
  FOR INSERT TO authenticated WITH CHECK (blocker_id = (SELECT auth.uid()));
DROP POLICY IF EXISTS "members remove their own blocks" ON public.community_blocks;
CREATE POLICY "members remove their own blocks" ON public.community_blocks
  FOR DELETE TO authenticated USING (blocker_id = (SELECT auth.uid()));

REVOKE ALL ON TABLE public.community_blocks FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.community_blocks TO authenticated;
-- No UPDATE: a block is added or removed, never re-pointed at someone else.

CREATE INDEX IF NOT EXISTS community_blocks_blocked_idx ON public.community_blocks (blocked_id);

-- ── 4 · server-owned columns on posts and comments ───────────────────────────────────────────
-- SECURITY INVOKER on purpose: current_user is the role that issued the write -- 'authenticated'
-- for a member, the definer's owner inside an RPC, service_role for the service path.
CREATE OR REPLACE FUNCTION public.community_content_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.moderation_state IS DISTINCT FROM 'visible'
       OR NEW.moderated_by IS NOT NULL OR NEW.moderated_at IS NOT NULL
       OR NEW.moderation_reason IS NOT NULL OR NEW.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'community: moderation and deletion are server-owned; a new % is visible', TG_TABLE_NAME
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF (NEW.moderation_state, NEW.moderated_by, NEW.moderated_at, NEW.moderation_reason, NEW.deleted_at)
     IS DISTINCT FROM
     (OLD.moderation_state, OLD.moderated_by, OLD.moderated_at, OLD.moderation_reason, OLD.deleted_at) THEN
    RAISE EXCEPTION 'community: moderation and deletion are server-owned (use delete_own_community_content)'
      USING ERRCODE = '42501';
  END IF;
  IF TG_TABLE_NAME = 'post_comments'
     AND (to_jsonb(NEW) ->> 'post_id') IS DISTINCT FROM (to_jsonb(OLD) ->> 'post_id') THEN
    RAISE EXCEPTION 'community: a comment stays on the post it was written on' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;

REVOKE ALL ON FUNCTION public.community_content_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_community_content_guard ON public.community_posts;
CREATE TRIGGER trg_community_content_guard
  BEFORE INSERT OR UPDATE ON public.community_posts
  FOR EACH ROW EXECUTE FUNCTION public.community_content_guard();
DROP TRIGGER IF EXISTS trg_community_content_guard ON public.post_comments;
CREATE TRIGGER trg_community_content_guard
  BEFORE INSERT OR UPDATE ON public.post_comments
  FOR EACH ROW EXECUTE FUNCTION public.community_content_guard();

-- ── 5 · read and write rules (all RESTRICTIVE: nothing becomes readable that was not) ────────
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['community_posts', 'post_comments'] LOOP
    -- Author-deleted content is gone for every member, the author included; the Admin layer
    -- keeps it (retention is the owner's -- NEW-MOD-RETENTION).
    EXECUTE format('DROP POLICY IF EXISTS "deleted content is gone" ON public.%I', t);
    EXECUTE format($q$CREATE POLICY "deleted content is gone" ON public.%I
                      AS RESTRICTIVE FOR SELECT TO authenticated
                      USING (deleted_at IS NULL OR public.admin_can('Community', 'view'))$q$, t);
    -- The blocker no longer sees the blocked author's posts or comments.
    EXECUTE format('DROP POLICY IF EXISTS "blocked authors are not shown" ON public.%I', t);
    EXECUTE format($q$CREATE POLICY "blocked authors are not shown" ON public.%1$I
                      AS RESTRICTIVE FOR SELECT TO authenticated
                      USING (%1$I.user_id IS NULL OR NOT EXISTS (
                               SELECT 1 FROM public.community_blocks b
                                WHERE b.blocker_id = (SELECT auth.uid())
                                  AND b.blocked_id = %1$I.user_id))$q$, t);
    -- Soft-delete default: a direct DELETE would be a hard delete around the RPC.
    EXECUTE format('DROP POLICY IF EXISTS "direct delete only in hard-delete mode" ON public.%I', t);
    EXECUTE format($q$CREATE POLICY "direct delete only in hard-delete mode" ON public.%I
                      AS RESTRICTIVE FOR DELETE TO authenticated
                      USING (public.community_delete_mode() = 'hard')$q$, t);
  END LOOP;
END $$;

-- A comment is readable only while its post is readable to the caller (the post's own policies
-- decide: moderation, deletion, blocks, and the Admin layer's arm).
DROP POLICY IF EXISTS "comments follow their post" ON public.post_comments;
CREATE POLICY "comments follow their post" ON public.post_comments
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.community_posts p WHERE p.id = post_comments.post_id));

-- One may comment on, or react to, only a post one can read.
DROP POLICY IF EXISTS "comment on a readable post" ON public.post_comments;
CREATE POLICY "comment on a readable post" ON public.post_comments
  AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM public.community_posts p WHERE p.id = post_comments.post_id));

DROP POLICY IF EXISTS "react to a readable post" ON public.post_reactions;
CREATE POLICY "react to a readable post" ON public.post_reactions
  AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM public.community_posts p WHERE p.id = post_reactions.post_id));

-- 'community' notifications (209's only community type) whose actor the recipient blocked are
-- not shown. Every other type -- coaching above all -- is untouched (NEW-MOD-BLOCK-SCOPE).
DROP POLICY IF EXISTS "community notifications from a blocked member are not shown" ON public.notifications;
CREATE POLICY "community notifications from a blocked member are not shown" ON public.notifications
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (type IS DISTINCT FROM 'community'
         OR actor_id IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.community_blocks b
                         WHERE b.blocker_id = notifications.recipient_id
                           AND b.blocked_id = notifications.actor_id));

-- ── 6 · delete own content ───────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.delete_own_community_content(p_target_type text, p_target_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_author uuid;
  v_deleted timestamptz;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_target_type = 'post' THEN
    SELECT user_id, deleted_at INTO v_author, v_deleted FROM public.community_posts WHERE id = p_target_id;
  ELSIF p_target_type = 'comment' THEN
    SELECT user_id, deleted_at INTO v_author, v_deleted FROM public.post_comments WHERE id = p_target_id;
  ELSE
    RAISE EXCEPTION 'target_type must be post or comment' USING ERRCODE = '22023';
  END IF;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'no such %', p_target_type USING ERRCODE = '22023';
  END IF;
  IF v_author IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'only the author may delete this %', p_target_type USING ERRCODE = '42501';
  END IF;
  IF v_deleted IS NOT NULL THEN
    RETURN 'already_deleted';
  END IF;

  IF public.community_delete_mode() = 'hard' THEN
    IF p_target_type = 'post' THEN
      DELETE FROM public.community_posts WHERE id = p_target_id;
    ELSE
      DELETE FROM public.post_comments WHERE id = p_target_id;
    END IF;
  ELSE
    IF p_target_type = 'post' THEN
      UPDATE public.community_posts SET deleted_at = now() WHERE id = p_target_id;
    ELSE
      UPDATE public.post_comments SET deleted_at = now() WHERE id = p_target_id;
    END IF;
  END IF;
  RETURN 'deleted';
END
$$;

ALTER FUNCTION public.delete_own_community_content(text, uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.delete_own_community_content(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_own_community_content(text, uuid) TO authenticated;

COMMENT ON FUNCTION public.delete_own_community_content(text, uuid) IS
  '233 · the author deletes their own post or comment. Soft (deleted_at) or hard per '
  'community_delete_mode(). Returns deleted | already_deleted. Not an Admin path: staff hide '
  'through admin_moderate_content (170), they do not delete.';

-- ── 7 · report reasons: a DRAFT list, INACTIVE (CAP-1-REASON is the owner's) ─────────────────
CREATE TABLE IF NOT EXISTS public.content_report_reasons (
  code       text PRIMARY KEY CHECK (code ~ '^[a-z][a-z_]{1,40}$'),
  label      text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 60),
  sort_order integer NOT NULL DEFAULT 100,
  active     boolean NOT NULL DEFAULT false
);

COMMENT ON TABLE public.content_report_reasons IS
  '233 · report reason categories. CAP-1-REASON is an OWNER decision (V5 §159). The seeded rows '
  'are a DRAFT and INACTIVE: members are offered only active rows, so today the app offers free '
  'text only, as 170 does. The owner activates/replaces the list by data, not by migration.';

ALTER TABLE public.content_report_reasons ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "members read the active reasons" ON public.content_report_reasons;
CREATE POLICY "members read the active reasons" ON public.content_report_reasons
  FOR SELECT TO authenticated USING (active);
REVOKE ALL ON TABLE public.content_report_reasons FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.content_report_reasons TO authenticated;

-- DRAFT -- NOT OWNER-APPROVED -- INACTIVE. Placeholders for the owner to accept, edit or delete.
INSERT INTO public.content_report_reasons (code, label, sort_order, active) VALUES
  ('spam',        'Spam or scam',                 10, false),
  ('harassment',  'Harassment or bullying',       20, false),
  ('hate',        'Hate speech',                  30, false),
  ('sexual',      'Sexual content',               40, false),
  ('violence',    'Violence or threats',          50, false),
  ('self_harm',   'Self-harm or suicide',         60, false),
  ('misinformation', 'Health misinformation',     70, false),
  ('other',       'Something else',               90, false)
ON CONFLICT (code) DO NOTHING;

-- ── 8 · content_reports, extended ────────────────────────────────────────────────────────────
ALTER TABLE public.content_reports ADD COLUMN IF NOT EXISTS reason_code text
  REFERENCES public.content_report_reasons(code);
ALTER TABLE public.content_reports ADD COLUMN IF NOT EXISTS target_author_id uuid;
ALTER TABLE public.content_reports ADD COLUMN IF NOT EXISTS target_snapshot text;
ALTER TABLE public.content_reports ADD COLUMN IF NOT EXISTS resolution text;
ALTER TABLE public.content_reports ADD COLUMN IF NOT EXISTS resolution_note text;

ALTER TABLE public.content_reports DROP CONSTRAINT IF EXISTS content_reports_target_type_check;
ALTER TABLE public.content_reports ADD CONSTRAINT content_reports_target_type_check
  CHECK (target_type = ANY (ARRAY['post'::text, 'comment'::text, 'user'::text]));

ALTER TABLE public.content_reports DROP CONSTRAINT IF EXISTS content_reports_resolution_check;
ALTER TABLE public.content_reports ADD CONSTRAINT content_reports_resolution_check
  CHECK (resolution IS NULL OR resolution = ANY (ARRAY['dismissed'::text, 'hidden'::text, 'restored'::text]));

-- NOT VALID: rows filed before 233 are not re-judged; every new or changed row is.
ALTER TABLE public.content_reports DROP CONSTRAINT IF EXISTS content_reports_reason_length;
ALTER TABLE public.content_reports ADD CONSTRAINT content_reports_reason_length
  CHECK (reason IS NULL OR char_length(reason) <= 1000) NOT VALID;
ALTER TABLE public.content_reports DROP CONSTRAINT IF EXISTS content_reports_resolution_note_length;
ALTER TABLE public.content_reports ADD CONSTRAINT content_reports_resolution_note_length
  CHECK (resolution_note IS NULL OR char_length(resolution_note) <= 1000) NOT VALID;

-- One OPEN report per reporter per target (was: one ever).
ALTER TABLE public.content_reports DROP CONSTRAINT IF EXISTS content_reports_one_per_reporter;
CREATE UNIQUE INDEX IF NOT EXISTS content_reports_one_open_per_reporter
  ON public.content_reports (reporter_id, target_type, target_id) WHERE resolved_at IS NULL;
CREATE INDEX IF NOT EXISTS content_reports_open_target_idx
  ON public.content_reports (target_type, target_id) WHERE resolved_at IS NULL;

-- A report is filed open, about something that exists and is not the reporter's own.
-- SECURITY DEFINER: the target may be hidden from the reporter (it was reported, then hidden),
-- and its author and text are recorded for the moderator, not shown to the reporter (§ grants).
CREATE OR REPLACE FUNCTION public.content_reports_file()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_author uuid;
  v_text   text;
  v_gone   timestamptz;
BEGIN
  IF NEW.resolved_at IS NOT NULL OR NEW.resolved_by IS NOT NULL
     OR NEW.resolution IS NOT NULL OR NEW.resolution_note IS NOT NULL THEN
    RAISE EXCEPTION 'a report is filed open' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := now();
  NEW.reason := nullif(btrim(coalesce(NEW.reason, '')), '');
  IF NEW.reason IS NOT NULL AND char_length(NEW.reason) > 1000 THEN
    RAISE EXCEPTION 'the report text is limited to 1000 characters' USING ERRCODE = '22001';
  END IF;
  IF NEW.reason_code IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.content_report_reasons r
                      WHERE r.code = NEW.reason_code AND r.active) THEN
    RAISE EXCEPTION 'reason_code % is not an active report reason', NEW.reason_code USING ERRCODE = '22023';
  END IF;

  IF NEW.target_type = 'post' THEN
    SELECT user_id, content, deleted_at INTO v_author, v_text, v_gone
      FROM public.community_posts WHERE id = NEW.target_id;
  ELSIF NEW.target_type = 'comment' THEN
    SELECT user_id, content, deleted_at INTO v_author, v_text, v_gone
      FROM public.post_comments WHERE id = NEW.target_id;
  ELSIF NEW.target_type = 'user' THEN
    SELECT id INTO v_author FROM public.user_profiles WHERE id = NEW.target_id;
  END IF;
  IF NOT FOUND OR v_gone IS NOT NULL THEN
    RAISE EXCEPTION 'no such % to report', NEW.target_type USING ERRCODE = '22023';
  END IF;
  -- A signed-in member's rule. The service path (no auth.uid(): QA tooling, D15/D16 labs) may
  -- file on any existing target.
  IF (SELECT auth.uid()) IS NOT NULL AND v_author IS NOT DISTINCT FROM NEW.reporter_id THEN
    RAISE EXCEPTION 'a member cannot report their own content or themselves' USING ERRCODE = '22023';
  END IF;
  NEW.target_author_id := v_author;
  NEW.target_snapshot  := left(v_text, 4000);
  RETURN NEW;
END
$$;

ALTER FUNCTION public.content_reports_file() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.content_reports_file() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_content_reports_file ON public.content_reports;
CREATE TRIGGER trg_content_reports_file
  BEFORE INSERT ON public.content_reports
  FOR EACH ROW EXECUTE FUNCTION public.content_reports_file();

-- A report is never changed by its reporter after submission: still no UPDATE or DELETE grant
-- (170). Members read only what they filed and its open/closed state, and insert only the five
-- columns they supply. resolved_by, resolution, resolution_note, target_author_id and
-- target_snapshot are the moderators' (read through admin_moderation_queue, 234).
REVOKE SELECT, INSERT ON TABLE public.content_reports FROM authenticated;
GRANT SELECT (id, reporter_id, target_type, target_id, reason_code, reason, created_at, resolved_at)
  ON TABLE public.content_reports TO authenticated;
GRANT INSERT (reporter_id, target_type, target_id, reason_code, reason)
  ON TABLE public.content_reports TO authenticated;

-- ── 9 · the member's report path: idempotent ─────────────────────────────────────────────────
-- SECURITY INVOKER: the insert goes through 170's "members file their own reports" policy, so
-- this function cannot file a report as anyone but the caller.
CREATE OR REPLACE FUNCTION public.report_community_content(
  p_target_type text,
  p_target_id   uuid,
  p_reason_code text DEFAULT NULL,
  p_reason      text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_id  uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_target_type IS NULL OR p_target_type NOT IN ('post', 'comment', 'user') THEN
    RAISE EXCEPTION 'target_type must be post, comment or user' USING ERRCODE = '22023';
  END IF;
  SELECT id INTO v_id FROM public.content_reports
   WHERE reporter_id = v_uid AND target_type = p_target_type AND target_id = p_target_id
     AND resolved_at IS NULL;
  IF FOUND THEN
    RETURN jsonb_build_object('status', 'duplicate', 'report_id', v_id);
  END IF;
  INSERT INTO public.content_reports (reporter_id, target_type, target_id, reason_code, reason)
  VALUES (v_uid, p_target_type, p_target_id, nullif(btrim(coalesce(p_reason_code, '')), ''), p_reason)
  ON CONFLICT (reporter_id, target_type, target_id) WHERE resolved_at IS NULL DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN  -- a concurrent filing of the same report won
    SELECT id INTO v_id FROM public.content_reports
     WHERE reporter_id = v_uid AND target_type = p_target_type AND target_id = p_target_id
       AND resolved_at IS NULL;
    RETURN jsonb_build_object('status', 'duplicate', 'report_id', v_id);
  END IF;
  RETURN jsonb_build_object('status', 'created', 'report_id', v_id);
END
$$;

REVOKE ALL ON FUNCTION public.report_community_content(text, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_community_content(text, uuid, text, text) TO authenticated;

COMMENT ON FUNCTION public.report_community_content(text, uuid, text, text) IS
  '233 · a member reports a post, comment or member. Idempotent while a report is open: '
  'returns {status: created|duplicate, report_id}. Validation is the BEFORE INSERT trigger''s, '
  'so a direct insert is held to the same rules.';

COMMIT;
