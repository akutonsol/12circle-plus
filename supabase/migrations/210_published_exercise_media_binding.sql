-- Migration 210. Published exercise media is bound to its record: the stored object behind a
-- published (or under-review) exercise cannot be replaced, moved, deleted or pre-planted by anyone
-- but a content editor, and an exercise row can only point at storage it owns.
-- (Storage/publishing engineering run, 2026-12-03; P4 storage review finding PUB-1 and closures
-- (a) and (b) of STORAGE_PUBLISHING_P4_2026-12-03.md section 6.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["210"]. Depends on 199 (exercise-media write policies; this file only
-- ADDS restrictive policies, so it holds whatever body 199's can_write_exercise_media ends up with).
--
-- THE DEFECTS (supabase/tests/local/storage_publish_210_replay.sh, FAIL rows on 000-209)
--   PUB-1  After an exercise is approved for every user, its author overwrites the object its
--          image_url / video_variants point at (Storage's upsert, or a move or delete+re-upload).
--          The row is untouched, so no review, trigger or audit sees it, and every user is served
--          the new bytes from the same public URL. Same during review: the author swaps the object
--          after the reviewer looked and before the reviewer approves.
--   DANGLE The row can point at a name that does not exist yet; the author uploads it after approval.
--   XREF   The row can point at storage it does not own -- another exercise's folder, the author's
--          own coach-media / avatar folder, a percent-encoded or dot-segment spelling -- where the
--          author (or someone else) can change the bytes with no lock on this exercise at all.
--   D7     (review D) The author adds an exercise_media child row with an outside URL to a published
--          exercise; others are served it although the exercise row never carried it.
--   Added in place after independent review 4 (cplus-run/core/REVIEW_4_STORAGE.md), file still
--   unapplied:
--   RV4-2  Rule 1 only saw literal "/storage/v1/" and "exercise-media/": "/storage/./v1/",
--          "%73torage", "exercise%2Dmedia", "storage//v1", "x/../v1", a backslash, a tab or a
--          newline inside the URL dodged it, and Dart / a browser / Storage resolve those spellings
--          to a foreign (or unlockable) object.
--   RV4-3  Child media rows added while the exercise was private were never re-checked when it
--          was published, so an outside URL survived publishing.
--   RV4-4  Rule 3 accepted any URL that was a SUBSTRING of any column (one quoted in the
--          description, a prefix of a carried URL) and the empty string.
--   Added in place after reviewer R2 (Phase 5, cplus-run/p5/REVIEW_R2_PAY_NOTIFY_STORAGE.md), file
--   still unapplied:
--   R2-1   Rule 1 judged only the PATH: another project's URL (https://x.supabase.co/storage/v1/...
--          exercise-media/exercises/<this id>/...), a lookalike host (proj.supabase.co.evil.example),
--          a userinfo host or a foreign host with a path in front published as "canonical", served
--          from storage the author controls. A reference is now the WHOLE URL run and must be
--          relative or exactly on the project's own origin -- the vault secret 'project_url' (076's
--          one-time setup, read by name through project_base_url()). Not configured, or not a plain
--          http(s) origin: every ABSOLUTE storage URL is refused (fail closed).
--   R2-4   media_text_normalised removed "seg/.." with a quadratic loop (20 000 segments: 2.5 s per
--          insert) and every helper was EXECUTE-able by anon through /rpc. The removal is now one
--          linear pass, the judged text is capped at 262 144 characters (a longer row is refused
--          23514, never judged partially) and anon has no EXECUTE on any helper.
--
-- THE RULES (each holds under every Decision-15 option -- D15, fallback, C, C-E -- and under either
-- publishing option G1 or G2, because none of them depends on WHO may publish):
--   1. A row's storage references are canonical and its own. Every occurrence of "/storage/v1/" or
--      "exercise-media/" in a custom_exercises row (any column) or an exercise_media url must read
--      exercise-media/exercises/<this exercise id>/<file>, file = [A-Za-z0-9][A-Za-z0-9._-]*
--      (optionally behind /storage/v1/object|render/image/public|sign|authenticated/, and then only
--      relative or on the project's own origin, R2-1). No other
--      bucket, no other exercise's folder, no %-escapes, no dot segments, no sub-folders. Outside
--      (non-storage) URLs are NOT judged here: whether they may be published is G1/G2's question.
--      References are found in the text as written AND in a normalised copy (tab/CR/LF removed,
--      %XX decoded repeatedly, '\' read as '/', dot segments and repeated slashes removed;
--      media_text_normalised); a reference that only the normalised copy shows is refused even
--      when it decodes to the exercise's own folder, because only a verbatim name is lockable.
--      A malformed escape ("%G1", a lone "%", "%00") never raises: inside a reference it leaves a
--      '%' or U+FFFD and is refused 23514; outside one (a description's "100%") it is not judged.
--      Checked on insert, when the references change, and when a row enters the published state;
--      an unrelated update of a legacy row is not blocked (the read-only audit lists legacy rows).
--      Entering the published state also re-checks every exercise_media row of the exercise
--      (RV4-3): a non-canonical/foreign storage reference refuses the publish (23514, any caller).
--   2. A PUBLISHED exercise = visibility 'global' AND submission_status in ('pending','approved')
--      (approved: served to every user by "all read global exercises"; pending: under review).
--      An exercise-media object whose name the published row (or one of its exercise_media rows)
--      references is IMMUTABLE except to a content editor (is_content_editor(): admin,
--      content_manager -- the reviewers): no overwrite, no move onto or away from it, no delete,
--      no upload into a referenced name that does not exist yet. Restrictive policies, so they
--      narrow every permissive policy 199 or its delta grants and widen nothing.
--      Unreferenced objects in the same folder stay writable by whoever 199 lets write there, so
--      the legitimate edit is: upload a NEW name, then change the row's URL. That change is a row
--      write, where the publishing rule lives (G1: back to review; G2: eligible coaches only).
--   3. While an exercise is published, an exercise_media row written by anyone but a content
--      editor (or the service role) must carry a URL the exercise row itself carries; a new URL
--      goes through the exercise row first. The app's sync (sync_exercise_relations) writes
--      exercise_media only from the same JSON it saved on the row.
--      "Carries" is EXACT equality (RV4-4) with a non-empty media URL of the row
--      (exercise_carried_media_urls): image_url, or the "url" (or string element) of
--      video_variants, video_assets (the sync's source), image_assets, form_correction_videos or
--      mobility_videos. A URL quoted in the description or tags, a prefix, or '' is not carried.
--      The same test runs on every child row when a non-editor publishes the exercise (RV4-3;
--      42501): fix or delete the child rows, then publish.
--      NOT enforced (RV4-5): deleting child rows of a published exercise. The app's own save path
--      (sync_exercise_relations, SECURITY DEFINER as the caller) deletes and re-inserts every
--      exercise_media row of the exercise on each save, so a delete block would break editing a
--      published exercise; removing media is also already possible through the row. Owner item.
--
-- NOT CHANGED (owner decisions, see REPORT_STORAGE.md): who publishes (G1/G2), who writes platform
-- media (Decision 15), whether exercise-media stays a PUBLIC bucket and publicly listable, whether
-- outside URLs may be published, what happens to a demoted author's content (D8), whether a
-- content_manager may see and approve the queue.
--
-- NOT in this file (review 4): RV4-1 (a SIGNED upload URL obtained while the exercise was
-- private lands after approval as the Storage superuser, past these policies; owner item OD-43,
-- needs hosted verification -- draft cplus-run/designs/sql/PROV_STORAGE_OBJECTS_LOCK_TRIGGER.sql)
-- and RV4-6 (anon can list the avatars bucket -- draft PROV_AVATARS_LISTING_OWN_FOLDER.sql).
--
-- Reversible: drop the three policies, the three triggers and the functions below.

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (integration review IR-6): migration 224 redefines exercise_storage_refs_ok() after this
  -- file. Applied AFTER migration 224, this file would silently put back the older body (224's registered published/ copies would be refused).
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'public' AND p.proname = 'exercise_storage_refs_ok'
                AND p.prosrc LIKE '%exercise-media/published/%') THEN
    RAISE EXCEPTION 'migration 210 must not be applied after migration 224: public.exercise_storage_refs_ok() already carries 224''s rule';
  END IF;
END
$order$;

-- ── helpers ──────────────────────────────────────────────────────────────────
-- The text a URL consumer actually resolves (review 4, RV4-2): Dart's Uri / a browser / the
-- Storage server read "/storage/./v1/", "%73torage", "exercise%2Dmedia", "storage//v1",
-- "x/../v1", a backslash and a tab or newline inside a URL as the plain spelling. This returns a
-- copy with ASCII tab/CR/LF removed, %XX escapes decoded (repeatedly, so double-encoding is undone;
-- %00 becomes U+FFFD; a malformed escape such as "%G1" or a lone "%" is left as it is, so a
-- reference containing it keeps its '%' and fails the canonical test), backslashes read as '/',
-- "." and "seg/.." segments removed and repeated slashes collapsed (not the "//" after a scheme).
-- It never raises: if anything goes wrong it returns a text holding a non-canonical reference,
-- so the row is refused (23514) instead of the trigger failing with an unrelated error.
CREATE OR REPLACE FUNCTION public.media_text_normalised(p_text text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  t text := coalesce(p_text, '');
  prev text;
  i int := 0;
  seg text;
  segs text[];
  outs text[] := '{}';
  k int := 0;
  j int := 0;
BEGIN
  -- reviewer R2-4: a size cap. Beyond it nothing is judged partially: the exception below turns
  -- into the non-canonical marker, so the row is refused (23514).
  IF length(t) > 262144 THEN
    RAISE EXCEPTION 'media text too long to judge' USING ERRCODE = '54000';
  END IF;
  t := translate(t, E'\t\r\n', '');
  LOOP
    prev := t;
    t := coalesce((SELECT string_agg(CASE WHEN m[1] IS NULL THEN m[2]
                                          WHEN m[1] = '%00' THEN chr(65533)
                                          ELSE chr(('x' || substr(m[1], 2))::bit(8)::int) END, '')
                     FROM regexp_matches(t, '(%[0-9A-Fa-f]{2})|([^%]+|%)', 'g') AS m), '');
    i := i + 1;
    EXIT WHEN t = prev OR i >= 8;
  END LOOP;
  t := replace(t, '\', '/');
  LOOP prev := t; t := regexp_replace(t, '/\.(/|$)', '/', 'g'); EXIT WHEN t = prev; END LOOP;
  -- "seg/.." removal in ONE pass over the '/'-separated parts with a stack (reviewer R2-4: the
  -- earlier fixpoint loop of single regexp replacements was quadratic). Same result as repeatedly
  -- replacing the leftmost '/(?!\.\.(/|$))[^/?#[:space:]"]+/\.\.(/|$)' with '/': a '..' part
  -- removes the part before it when that part is non-empty, is not '..', holds none of ? # " or
  -- white space, and is itself preceded by a '/' (it is not the first part).
  segs := string_to_array(t, '/');
  FOREACH seg IN ARRAY coalesce(segs, '{}'::text[]) LOOP
    j := j + 1;
    IF seg = '..' AND k >= 2 AND outs[k] <> '' AND outs[k] <> '..' AND outs[k] !~ '[?#[:space:]"]' THEN
      k := k - 1;
      IF j = array_length(segs, 1) THEN k := k + 1; outs[k] := ''; END IF;
    ELSE
      k := k + 1; outs[k] := seg;
    END IF;
  END LOOP;
  t := coalesce(array_to_string(outs[1:k], '/'), '');
  LOOP prev := t; t := regexp_replace(t, '([^:/])//+', '\1/', 'g'); EXIT WHEN t = prev; END LOOP;
  RETURN t;
EXCEPTION WHEN OTHERS THEN
  RETURN ' /storage/v1/%undecodable ';
END $$;

-- Every storage reference in a text: the WHOLE run of characters (up to whitespace, a double
-- quote, '?' or '#', on both sides) that contains "/storage/v1/" or "exercise-media/" -- so the
-- scheme and host of a URL are part of the reference and judged with it (reviewer R2-1: a run
-- such as https://evil.example/sub/storage/v1/... is one reference, never the relative-looking
-- tail) -- in the text AS WRITTEN and in its normalised copy (above). A
-- reference found in the normalised copy that is not also found, character for character, in the
-- text as written is returned with the prefix "normalised-only:", so it fails the canonical test:
-- the spelling resolves to a storage object but does not NAME it, and only a reference that names
-- the object verbatim makes the object lockable (exercise_media_object_locked matches the stored
-- text). This holds even when the decoded spelling points into the exercise's own folder.
-- Case-insensitive on purpose: a differently-cased spelling is caught here and then refused by the
-- case-sensitive canonical test.
CREATE OR REPLACE FUNCTION public.exercise_storage_refs(p_text text)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  WITH raw AS (
    SELECT m[1] AS ref
      FROM regexp_matches(coalesce(p_text, ''),
                          '([^[:space:]"?#]*(?:/storage/v1/|exercise-media/)[^[:space:]"?#]*)', 'gi') AS m),
  norm AS (
    SELECT m[1] AS ref
      FROM regexp_matches(public.media_text_normalised(p_text),
                          '([^[:space:]"?#]*(?:/storage/v1/|exercise-media/)[^[:space:]"?#]*)', 'gi') AS m)
  SELECT coalesce(array_agg(DISTINCT s.ref ORDER BY s.ref), '{}'::text[])
    FROM (SELECT raw.ref FROM raw
          UNION ALL
          SELECT 'normalised-only:' || norm.ref FROM norm
           WHERE NOT EXISTS (SELECT 1 FROM raw WHERE raw.ref = norm.ref)) AS s;
$$;

-- The text of a custom_exercises row that rule 1 judges: its JSON form (every column, as before)
-- followed by every string value in it, unescaped, one per space-separated slot -- so a tab,
-- newline or backslash inside a value is normalised as the URL consumer reads it rather than as
-- its JSON escape.
CREATE OR REPLACE FUNCTION public.exercise_row_media_text(p_row jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT coalesce(p_row::text, '') || ' '
      || coalesce((SELECT string_agg(v #>> '{}', ' ')
                     FROM jsonb_path_query(coalesce(p_row, '{}'::jsonb), 'strict $.**') AS v
                    WHERE jsonb_typeof(v) = 'string'), '');
$$;

-- The media URLs a custom_exercises row itself carries (rule 3): image_url, and the "url" of each
-- element (or the element itself, when it is a string) of the media arrays video_variants (the
-- app's form), video_assets (what sync_exercise_relations turns into exercise_media rows),
-- image_assets, form_correction_videos and mobility_videos. Empty strings are never carried.
CREATE OR REPLACE FUNCTION public.exercise_carried_media_urls(p_row jsonb)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT coalesce(array_agg(DISTINCT u), '{}'::text[])
    FROM (SELECT p_row->>'image_url' AS u
          UNION ALL
          SELECT CASE jsonb_typeof(el) WHEN 'object' THEN el->>'url'
                                       WHEN 'string' THEN el #>> '{}' END
            FROM unnest(ARRAY['video_variants', 'video_assets', 'image_assets',
                              'form_correction_videos', 'mobility_videos']) AS k(col),
                 LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(p_row->k.col) = 'array'
                                                   THEN p_row->k.col ELSE '[]'::jsonb END) AS el) s
   WHERE coalesce(u, '') <> '';
$$;

-- The project's own storage origin, e.g. https://<ref>.supabase.co (reviewer R2-1): the config
-- value 076 already keeps, the vault secret 'project_url' read by name through
-- public.project_base_url(). NULL when it is not set or not a plain http(s) origin -- then no
-- absolute storage URL can be shown to be the project's own, and rule 1 refuses every one
-- (fail closed); relative references keep working. It must equal the SUPABASE_URL the app is
-- built with (getPublicUrl builds every stored URL from it).
CREATE OR REPLACE FUNCTION public.exercise_media_origin()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  o text;
BEGIN
  o := public.project_base_url();
  IF o IS NULL OR o !~ '^https?://[^/[:space:]"?#@\\]+$' THEN
    RETURN NULL;
  END IF;
  RETURN o;
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END $$;

-- The storage path of a reference found by exercise_storage_refs, or NULL when the reference is
-- not the project's own storage (reviewer R2-1): relative ("/storage/v1/...", "exercise-media/...")
-- or exactly on exercise_media_origin() followed by "/storage/v1/". Another project, a lookalike
-- host (proj.supabase.co.evil.example), a userinfo host, another scheme or a protocol-relative
-- host gives NULL, and rule 1 refuses it like any non-canonical reference.
CREATE OR REPLACE FUNCTION public.exercise_storage_ref_path(p_ref text)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE
           WHEN p_ref ~ '^(/storage/v1/|/?exercise-media/)' THEN p_ref
           WHEN o.origin IS NOT NULL AND starts_with(p_ref, o.origin || '/storage/v1/')
             THEN substr(p_ref, length(o.origin) + 1)
           ELSE NULL
         END
    FROM (SELECT public.exercise_media_origin() AS origin) o;
$$;

CREATE OR REPLACE FUNCTION public.exercise_storage_refs_ok(p_exercise_id uuid, p_text text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT NOT EXISTS (
    SELECT 1 FROM unnest(public.exercise_storage_refs(p_text)) AS r(ref)
     WHERE p_exercise_id IS NULL
        OR coalesce(public.exercise_storage_ref_path(r.ref), '')
           !~ ('^(/storage/v1/(object|render/image)/(public|sign|authenticated)/|/)?'
               || 'exercise-media/exercises/' || p_exercise_id::text
               || '/[A-Za-z0-9][A-Za-z0-9._-]{0,254}$'));
$$;

CREATE OR REPLACE FUNCTION public.exercise_is_published(p_visibility text, p_submission_status text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT coalesce(p_visibility = 'global' AND p_submission_status IN ('pending', 'approved'), false);
$$;

-- Is this exercise-media object served (or under review) as part of a published exercise?
CREATE OR REPLACE FUNCTION public.exercise_media_object_locked(p_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.custom_exercises e
     WHERE (storage.foldername(p_name))[1] = 'exercises'
       AND e.id::text = (storage.foldername(p_name))[2]
       AND public.exercise_is_published(e.visibility, e.submission_status)
       AND (strpos(to_jsonb(e)::text, 'exercise-media/' || p_name) > 0
            OR EXISTS (SELECT 1 FROM public.exercise_media m
                        WHERE m.exercise_id = e.id
                          AND strpos(m.url, 'exercise-media/' || p_name) > 0)));
$$;

-- The predicate of the three restrictive policies.
CREATE OR REPLACE FUNCTION public.storage_write_keeps_published_media(p_bucket text, p_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p_bucket IS DISTINCT FROM 'exercise-media'
      OR NOT public.exercise_media_object_locked(p_name)
      OR public.is_content_editor();
$$;

-- Reviewer R2-4: none of the helpers is for anon (/rpc). authenticated keeps EXECUTE because the
-- rule-1 trigger runs as the caller; service_role because it writes rows too.
REVOKE ALL ON FUNCTION public.media_text_normalised(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_storage_refs(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_row_media_text(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_carried_media_urls(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_media_origin() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_storage_ref_path(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_storage_refs_ok(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exercise_is_published(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.media_text_normalised(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_storage_refs(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_row_media_text(jsonb) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_carried_media_urls(jsonb) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_media_origin() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_storage_ref_path(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_storage_refs_ok(uuid, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.exercise_is_published(text, text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.exercise_media_object_locked(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_media_object_locked(text) TO authenticated;
REVOKE ALL ON FUNCTION public.storage_write_keeps_published_media(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.storage_write_keeps_published_media(text, text) TO authenticated;

-- ── rule 2: storage.objects ──────────────────────────────────────────────────
-- TO public, so no role is outside them. CASE fixes the evaluation order: other buckets are never
-- touched, and a caller without a user (anon) may not write exercise-media at all -- no permissive
-- policy ever let it, and this way the helper needs no EXECUTE grant to anon.
DROP POLICY IF EXISTS "published exercise media is immutable (upload)" ON storage.objects;
CREATE POLICY "published exercise media is immutable (upload)" ON storage.objects
  AS RESTRICTIVE FOR INSERT TO public
  WITH CHECK (CASE WHEN bucket_id IS DISTINCT FROM 'exercise-media' THEN true
                   WHEN (SELECT auth.uid()) IS NULL THEN false
                   ELSE public.storage_write_keeps_published_media(bucket_id, name) END);

DROP POLICY IF EXISTS "published exercise media is immutable (overwrite, move)" ON storage.objects;
CREATE POLICY "published exercise media is immutable (overwrite, move)" ON storage.objects
  AS RESTRICTIVE FOR UPDATE TO public
  USING (CASE WHEN bucket_id IS DISTINCT FROM 'exercise-media' THEN true
              WHEN (SELECT auth.uid()) IS NULL THEN false
              ELSE public.storage_write_keeps_published_media(bucket_id, name) END)
  WITH CHECK (CASE WHEN bucket_id IS DISTINCT FROM 'exercise-media' THEN true
                   WHEN (SELECT auth.uid()) IS NULL THEN false
                   ELSE public.storage_write_keeps_published_media(bucket_id, name) END);

DROP POLICY IF EXISTS "published exercise media is immutable (delete)" ON storage.objects;
CREATE POLICY "published exercise media is immutable (delete)" ON storage.objects
  AS RESTRICTIVE FOR DELETE TO public
  USING (CASE WHEN bucket_id IS DISTINCT FROM 'exercise-media' THEN true
              WHEN (SELECT auth.uid()) IS NULL THEN false
              ELSE public.storage_write_keeps_published_media(bucket_id, name) END);

-- ── rule 1: custom_exercises references ─────────────────────────────────────
CREATE OR REPLACE FUNCTION public.enforce_exercise_storage_refs()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_new text := public.exercise_row_media_text(to_jsonb(NEW));
BEGIN
  IF TG_OP = 'INSERT'
     OR NEW.id IS DISTINCT FROM OLD.id
     OR public.exercise_storage_refs(v_new)
        IS DISTINCT FROM public.exercise_storage_refs(public.exercise_row_media_text(to_jsonb(OLD)))
     OR (public.exercise_is_published(NEW.visibility, NEW.submission_status)
         AND NOT public.exercise_is_published(OLD.visibility, OLD.submission_status)) THEN
    IF NOT public.exercise_storage_refs_ok(NEW.id, v_new) THEN
      RAISE EXCEPTION 'custom_exercises: storage media must be exercise-media/exercises/%/<file> (letters, digits, . _ -)', NEW.id
        USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_exercise_storage_refs() FROM PUBLIC, anon, authenticated;

-- "zz_": BEFORE triggers fire in name order, so this sees the row after every other BEFORE
-- trigger (updated_at, and a publishing trigger such as G1's) has finished with it.
DROP TRIGGER IF EXISTS zz_exercise_storage_refs ON public.custom_exercises;
CREATE TRIGGER zz_exercise_storage_refs BEFORE INSERT OR UPDATE ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.enforce_exercise_storage_refs();

-- ── rules 1 and 3 at the moment of publishing: the exercise_media children ──────
-- (review 4, RV4-3) Child rows written while the exercise was private were judged only by rule 1
-- of their day; rule 3 did not apply. Entering the published state re-checks every child row:
--   * any caller: each child's storage references must be canonical and in this exercise's
--     folder (rule 1; 23514);
--   * a caller with a user who is not a content editor: each child's URL must be non-empty and
--     one the row carries (exercise_carried_media_urls, exact match; rule 3; 42501).
-- The fix is to correct or delete the child rows (or the app's sync, which rewrites them from the
-- row's JSON) and publish again. INSERT needs no check: a new row has no children yet.
-- SECURITY DEFINER so the check sees every child whatever the caller's read policies.
CREATE OR REPLACE FUNCTION public.enforce_exercise_children_on_publish()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_carried text[];
BEGIN
  IF public.exercise_is_published(NEW.visibility, NEW.submission_status)
     AND NOT public.exercise_is_published(OLD.visibility, OLD.submission_status) THEN
    IF EXISTS (SELECT 1 FROM public.exercise_media m
                WHERE m.exercise_id = NEW.id
                  AND NOT public.exercise_storage_refs_ok(NEW.id, m.url)) THEN
      RAISE EXCEPTION 'custom_exercises: a media row of exercise % holds a storage reference outside exercise-media/exercises/%/<file>; fix it before publishing', NEW.id, NEW.id
        USING ERRCODE = '23514';
    END IF;
    IF (SELECT auth.uid()) IS NOT NULL AND NOT public.is_content_editor() THEN
      v_carried := public.exercise_carried_media_urls(to_jsonb(NEW));
      IF EXISTS (SELECT 1 FROM public.exercise_media m
                  WHERE m.exercise_id = NEW.id
                    AND NOT (m.url <> '' AND m.url = ANY (v_carried))) THEN
        RAISE EXCEPTION 'custom_exercises: a media row of exercise % carries a URL the exercise does not; fix it before publishing', NEW.id
          USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_exercise_children_on_publish() FROM PUBLIC, anon, authenticated;

-- Sorts after zz_exercise_storage_refs, so it too sees the row every other BEFORE trigger produced.
DROP TRIGGER IF EXISTS zz_exercise_storage_refs_publish ON public.custom_exercises;
CREATE TRIGGER zz_exercise_storage_refs_publish BEFORE UPDATE ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.enforce_exercise_children_on_publish();

-- ── rules 1 and 3: exercise_media rows ───────────────────────────────────────
CREATE OR REPLACE FUNCTION public.enforce_exercise_media_row()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.exercise_storage_refs_ok(NEW.exercise_id, NEW.url) THEN
    RAISE EXCEPTION 'exercise_media: storage media must be exercise-media/exercises/%/<file>', NEW.exercise_id
      USING ERRCODE = '23514';
  END IF;
  -- Rule 3 (review 4, RV4-4): EXACT match with a media URL the row carries -- not a substring of
  -- any column (a URL quoted in the description is not carried media), and never ''.
  IF (SELECT auth.uid()) IS NOT NULL AND NOT public.is_content_editor()
     AND EXISTS (SELECT 1 FROM public.custom_exercises e
                  WHERE e.id = NEW.exercise_id
                    AND public.exercise_is_published(e.visibility, e.submission_status)
                    AND NOT (NEW.url <> ''
                             AND NEW.url = ANY (public.exercise_carried_media_urls(to_jsonb(e))))) THEN
    RAISE EXCEPTION 'exercise_media: a published exercise is served only media its own record carries'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_exercise_media_row() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS zz_exercise_media_row ON public.exercise_media;
CREATE TRIGGER zz_exercise_media_row BEFORE INSERT OR UPDATE ON public.exercise_media
  FOR EACH ROW EXECUTE FUNCTION public.enforce_exercise_media_row();

COMMIT;
