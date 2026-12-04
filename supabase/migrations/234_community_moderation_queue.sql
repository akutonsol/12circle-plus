-- Migration 234. Community moderation queue and its append-only trail (OD-33 / D-APP-3).
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["234"]. Owner gate: OD-33, applied with 233.
--
-- DEPENDS ON (by number): 156 (admin_can), 170 (content_reports, admin_moderate_content,
-- admin_resolve_report), 233 (deleted_at, content_reports.resolution / resolution_note /
-- target_author_id / target_snapshot / reason_code). 234 refuses to apply without 233.
--
-- WHO MAY MODERATE IS NOT DECIDED HERE. It is the EXISTING Admin layer: reading the queue and the
-- trail needs admin_can('Community','view'), acting needs admin_can('Community','update')
-- (content_editor today, admin_role_capabilities). No new role, grant or authority is added.
-- Whether anyone beyond that should moderate is an owner decision (NEW-MOD-STAFF).
--
-- WHAT IT ADDS
--   1. moderation_actions -- APPEND-ONLY. One row per moderation event, written by triggers so
--      that EVERY path is recorded, including 170's admin_moderate_content and
--      admin_resolve_report called directly:
--        content_hidden / content_removed / content_restored  (moderation_state changed)
--        content_deleted_by_author                            (deleted_at set, 233)
--        content_hard_deleted                                 (row deleted: hard-delete mode only)
--        report_resolved                                      (a report closed; with resolution)
--      actor (auth.uid(), NULL on the service path), target, the content's author (subject),
--      report id, resolution and the moderator's reason. UPDATE, DELETE and TRUNCATE are refused
--      by trigger for every role, and no role is granted them. Members cannot read it; the Admin
--      layer reads it under Community/view. 170's audit_events record (pseudonymised, no reason
--      text) is unchanged and still written. Retention of this trail is the owner's
--      (NEW-MOD-RETENTION): a purge needs a migration that drops the append-only trigger.
--   2. admin_moderation_queue(limit) -- the OPEN reports grouped by target, oldest first, with
--      the context a moderator needs: how many open reports, the reporters' categories and words
--      (never the reporters' identities), the content's author, its current state, its current
--      text and the text as first reported (233's snapshot). Community/view.
--   3. admin_act_on_reports(target_type, target_id, action, reason) -- ONE atomic call:
--        dismiss : the content is left as it is; every open report on it is closed 'dismissed'
--        hide    : admin_moderate_content(..., 'hidden', reason) -- reason REQUIRED (170) -- and
--                  every open report on it is closed 'hidden'
--        restore : admin_moderate_content(..., 'visible', reason) and open reports closed 'restored'
--      A reported MEMBER ('user') can only be dismissed here: suspending an account is not a
--      community-content action and is not built (NEW-MOD-ACCOUNT-ACTION). Community/update.
--      The app's previous two-call Hide (moderate, then resolve) could leave the content hidden
--      with its report still open; and it sent no reason, which 170 refuses -- so Hide never
--      worked from the app. This replaces it.
--
-- NOT DECIDED HERE (owner): auto-hide thresholds (nothing is hidden without a moderator),
-- whether reported content is hidden for the reporter at once (it is not), notifications to the
-- reported member or to the reporter (none are sent), appeals (CAP-1-APPEAL), legal escalation.
--
-- ROLLBACK: DROP FUNCTION public.admin_act_on_reports(text, uuid, text, text);
--   DROP FUNCTION public.admin_moderation_queue(integer);
--   DROP TRIGGER trg_moderation_actions_content ON public.community_posts / public.post_comments;
--   DROP TRIGGER trg_moderation_actions_content_delete ON public.community_posts / public.post_comments;
--   DROP TRIGGER trg_moderation_actions_report ON public.content_reports;
--   DROP FUNCTION public.moderation_actions_record_content(), public.moderation_actions_record_report();
--   DROP TABLE public.moderation_actions (drops the trail: an owner decision, not a rollback step
--   to take lightly).

BEGIN;

DO $pre$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = 'public.content_reports'::regclass
                    AND attname = 'resolution_note' AND NOT attisdropped)
     OR NOT EXISTS (SELECT 1 FROM pg_attribute
                     WHERE attrelid = 'public.community_posts'::regclass
                       AND attname = 'deleted_at' AND NOT attisdropped) THEN
    RAISE EXCEPTION '234 requires migration 233 (content_reports.resolution_note, deleted_at)';
  END IF;
END
$pre$;

-- ── 1 · the append-only trail ────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.moderation_actions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  occurred_at timestamptz NOT NULL DEFAULT now(),
  actor_id    uuid,           -- no FK: the trail outlives accounts
  action      text NOT NULL,
  target_type text NOT NULL,
  target_id   uuid NOT NULL,
  subject_id  uuid,           -- the content's author / the reported member
  report_id   uuid,
  resolution  text,
  reason      text,
  CONSTRAINT moderation_actions_action_check CHECK (action = ANY (ARRAY[
    'content_hidden', 'content_removed', 'content_restored',
    'content_deleted_by_author', 'content_hard_deleted', 'report_resolved'])),
  CONSTRAINT moderation_actions_target_type_check
    CHECK (target_type = ANY (ARRAY['post'::text, 'comment'::text, 'user'::text]))
);

COMMENT ON TABLE public.moderation_actions IS
  '234 · APPEND-ONLY moderation trail, written by triggers on community_posts, post_comments '
  'and content_reports. UPDATE/DELETE/TRUNCATE refused for every role. Readable by the Admin '
  'layer (Community/view) only. Retention: owner (NEW-MOD-RETENTION).';

CREATE INDEX IF NOT EXISTS moderation_actions_target_idx
  ON public.moderation_actions (target_type, target_id, occurred_at);

ALTER TABLE public.moderation_actions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "admin layer reads the moderation trail" ON public.moderation_actions;
CREATE POLICY "admin layer reads the moderation trail" ON public.moderation_actions
  FOR SELECT TO authenticated USING (public.admin_can('Community', 'view'));

REVOKE ALL ON TABLE public.moderation_actions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.moderation_actions TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.moderation_actions_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'moderation_actions is append-only (% refused)', TG_OP USING ERRCODE = '42501';
END
$$;
REVOKE ALL ON FUNCTION public.moderation_actions_append_only() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_moderation_actions_append_only ON public.moderation_actions;
CREATE TRIGGER trg_moderation_actions_append_only
  BEFORE UPDATE OR DELETE ON public.moderation_actions
  FOR EACH ROW EXECUTE FUNCTION public.moderation_actions_append_only();
DROP TRIGGER IF EXISTS trg_moderation_actions_no_truncate ON public.moderation_actions;
CREATE TRIGGER trg_moderation_actions_no_truncate
  BEFORE TRUNCATE ON public.moderation_actions
  FOR EACH STATEMENT EXECUTE FUNCTION public.moderation_actions_append_only();

-- ── 2 · the writers (triggers: every path is recorded) ──────────────────────────────────────
CREATE OR REPLACE FUNCTION public.moderation_actions_record_content()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_type text := CASE TG_TABLE_NAME WHEN 'community_posts' THEN 'post' ELSE 'comment' END;
BEGIN
  IF TG_OP = 'DELETE' THEN
    INSERT INTO public.moderation_actions (actor_id, action, target_type, target_id, subject_id)
    VALUES ((SELECT auth.uid()), 'content_hard_deleted', v_type, OLD.id, OLD.user_id);
    RETURN OLD;
  END IF;
  IF NEW.moderation_state IS DISTINCT FROM OLD.moderation_state THEN
    INSERT INTO public.moderation_actions (actor_id, action, target_type, target_id, subject_id, reason)
    VALUES ((SELECT auth.uid()),
            CASE NEW.moderation_state WHEN 'hidden' THEN 'content_hidden'
                                      WHEN 'removed' THEN 'content_removed'
                                      ELSE 'content_restored' END,
            v_type, NEW.id, NEW.user_id, NEW.moderation_reason);
  END IF;
  IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
    INSERT INTO public.moderation_actions (actor_id, action, target_type, target_id, subject_id)
    VALUES ((SELECT auth.uid()), 'content_deleted_by_author', v_type, NEW.id, NEW.user_id);
  END IF;
  RETURN NEW;
END
$$;
ALTER FUNCTION public.moderation_actions_record_content() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.moderation_actions_record_content() FROM PUBLIC, anon, authenticated;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['community_posts', 'post_comments'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_moderation_actions_content ON public.%I', t);
    EXECUTE format($q$CREATE TRIGGER trg_moderation_actions_content
                      AFTER UPDATE OF moderation_state, deleted_at ON public.%I
                      FOR EACH ROW EXECUTE FUNCTION public.moderation_actions_record_content()$q$, t);
    EXECUTE format('DROP TRIGGER IF EXISTS trg_moderation_actions_content_delete ON public.%I', t);
    EXECUTE format($q$CREATE TRIGGER trg_moderation_actions_content_delete
                      AFTER DELETE ON public.%I
                      FOR EACH ROW EXECUTE FUNCTION public.moderation_actions_record_content()$q$, t);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.moderation_actions_record_report()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF OLD.resolved_at IS NULL AND NEW.resolved_at IS NOT NULL THEN
    INSERT INTO public.moderation_actions
      (actor_id, action, target_type, target_id, subject_id, report_id, resolution, reason)
    VALUES ((SELECT auth.uid()), 'report_resolved', NEW.target_type, NEW.target_id,
            NEW.target_author_id, NEW.id, NEW.resolution, NEW.resolution_note);
  END IF;
  RETURN NEW;
END
$$;
ALTER FUNCTION public.moderation_actions_record_report() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.moderation_actions_record_report() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_moderation_actions_report ON public.content_reports;
CREATE TRIGGER trg_moderation_actions_report
  AFTER UPDATE OF resolved_at ON public.content_reports
  FOR EACH ROW EXECUTE FUNCTION public.moderation_actions_record_report();

-- ── 3 · the queue ───────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_moderation_queue(p_limit integer DEFAULT 50)
RETURNS TABLE (
  target_type       text,
  target_id         uuid,
  open_reports      integer,
  first_reported_at timestamptz,
  last_reported_at  timestamptz,
  reason_codes      text[],
  reasons           text[],
  author_id         uuid,
  author_name       text,
  moderation_state  text,
  author_deleted    boolean,
  current_text      text,
  reported_text     text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF (SELECT auth.uid()) IS NULL OR NOT public.admin_can('Community', 'view') THEN
    RAISE EXCEPTION 'not authorized: Community/view is required' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  WITH open AS (
    SELECT r.target_type AS tt, r.target_id AS tid,
           count(*)::integer AS n,
           min(r.created_at) AS first_at, max(r.created_at) AS last_at,
           array_remove(array_agg(DISTINCT r.reason_code), NULL) AS codes,
           array_remove(array_agg(r.reason ORDER BY r.created_at), NULL) AS texts,
           (array_agg(r.target_author_id ORDER BY r.created_at))[1] AS author,
           (array_agg(r.target_snapshot ORDER BY r.created_at))[1] AS snap
      FROM public.content_reports r
     WHERE r.resolved_at IS NULL
     GROUP BY r.target_type, r.target_id
  )
  SELECT o.tt, o.tid, o.n, o.first_at, o.last_at, o.codes, o.texts,
         o.author,
         nullif(btrim(coalesce(up.first_name, '') || ' ' || coalesce(up.last_name, '')), ''),
         coalesce(p.moderation_state, c.moderation_state),
         coalesce(p.deleted_at, c.deleted_at) IS NOT NULL,
         left(coalesce(p.content, c.content), 4000),
         o.snap
    FROM open o
    LEFT JOIN public.community_posts p ON o.tt = 'post'    AND p.id = o.tid
    LEFT JOIN public.post_comments   c ON o.tt = 'comment' AND c.id = o.tid
    LEFT JOIN public.user_profiles  up ON up.id = o.author
   ORDER BY o.first_at ASC, o.tid
   LIMIT greatest(1, least(coalesce(p_limit, 50), 200));
END
$$;

ALTER FUNCTION public.admin_moderation_queue(integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_moderation_queue(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_moderation_queue(integer) TO authenticated;

COMMENT ON FUNCTION public.admin_moderation_queue(integer) IS
  '234 · the OPEN reports grouped by target, oldest first, with context. Community/view. The '
  'reporters are never named. reason_codes stay empty until the owner activates a list '
  '(CAP-1-REASON).';

-- ── 4 · acting on a target's reports ─────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_act_on_reports(
  p_target_type text,
  p_target_id   uuid,
  p_action      text,
  p_reason      text DEFAULT NULL
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_n   integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF NOT public.admin_can('Community', 'update') THEN
    RAISE EXCEPTION 'not authorized: Community/update is required' USING ERRCODE = '42501';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('dismiss', 'hide', 'restore') THEN
    RAISE EXCEPTION 'action must be dismiss, hide or restore' USING ERRCODE = '22023';
  END IF;
  IF p_target_type IS NULL OR p_target_type NOT IN ('post', 'comment', 'user') THEN
    RAISE EXCEPTION 'target_type must be post, comment or user' USING ERRCODE = '22023';
  END IF;
  IF p_target_type = 'user' AND p_action <> 'dismiss' THEN
    RAISE EXCEPTION 'a report about a member can only be dismissed here' USING ERRCODE = '22023';
  END IF;
  p_reason := nullif(btrim(coalesce(p_reason, '')), '');
  IF p_reason IS NOT NULL AND char_length(p_reason) > 1000 THEN
    RAISE EXCEPTION 'the reason is limited to 1000 characters' USING ERRCODE = '22001';
  END IF;

  -- The content change goes through 170's governed path: its own checks (target exists, a reason
  -- to hide), its own audit_events record, and it never writes `content`.
  IF p_action = 'hide' THEN
    PERFORM public.admin_moderate_content(p_target_type, p_target_id, 'hidden', p_reason);
  ELSIF p_action = 'restore' THEN
    PERFORM public.admin_moderate_content(p_target_type, p_target_id, 'visible', p_reason);
  END IF;

  UPDATE public.content_reports
     SET resolved_at = now(), resolved_by = v_uid,
         resolution = CASE p_action WHEN 'dismiss' THEN 'dismissed'
                                    WHEN 'hide'    THEN 'hidden'
                                    ELSE 'restored' END,
         resolution_note = p_reason
   WHERE target_type = p_target_type AND target_id = p_target_id AND resolved_at IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;

  IF p_action = 'dismiss' AND v_n = 0 THEN
    RAISE EXCEPTION 'no open report on this %', p_target_type USING ERRCODE = '22023';
  END IF;
  RETURN v_n;
END
$$;

ALTER FUNCTION public.admin_act_on_reports(text, uuid, text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_act_on_reports(text, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_act_on_reports(text, uuid, text, text) TO authenticated;

COMMENT ON FUNCTION public.admin_act_on_reports(text, uuid, text, text) IS
  '234 · dismiss | hide | restore a reported target and close every open report on it, in one '
  'transaction. Community/update. hide needs a reason (170). Returns the number of reports '
  'closed. Every step is recorded in moderation_actions by trigger.';

COMMIT;
