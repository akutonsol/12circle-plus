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
--
-- THE RULES (each holds under every Decision-15 option -- D15, fallback, C, C-E -- and under either
-- publishing option G1 or G2, because none of them depends on WHO may publish):
--   1. A row's storage references are canonical and its own. Every occurrence of "/storage/v1/" or
--      "exercise-media/" in a custom_exercises row (any column) or an exercise_media url must read
--      exercise-media/exercises/<this exercise id>/<file>, file = [A-Za-z0-9][A-Za-z0-9._-]*
--      (optionally behind /storage/v1/object|render/image/public|sign|authenticated/). No other
--      bucket, no other exercise's folder, no %-escapes, no dot segments, no sub-folders. Outside
--      (non-storage) URLs are NOT judged here: whether they may be published is G1/G2's question.
--      Checked on insert, when the references change, and when a row enters the published state;
--      an unrelated update of a legacy row is not blocked (the read-only audit lists legacy rows).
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
--
-- NOT CHANGED (owner decisions, see REPORT_STORAGE.md): who publishes (G1/G2), who writes platform
-- media (Decision 15), whether exercise-media stays a PUBLIC bucket and publicly listable, whether
-- outside URLs may be published, what happens to a demoted author's content (D8), whether a
-- content_manager may see and approve the queue.
--
-- Reversible: drop the three policies, the two triggers and the functions below.

BEGIN;

-- ── helpers ──────────────────────────────────────────────────────────────────
-- Every storage reference in a text: "/storage/v1/..." or "exercise-media/..." up to whitespace,
-- a double quote, '?' or '#'. Case-insensitive on purpose: a differently-cased spelling is caught
-- here and then refused by the case-sensitive canonical test.
CREATE OR REPLACE FUNCTION public.exercise_storage_refs(p_text text)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT coalesce(array_agg(DISTINCT m[1] ORDER BY m[1]), '{}'::text[])
    FROM regexp_matches(coalesce(p_text, ''),
                        '(/storage/v1/[^[:space:]"?#]*|exercise-media/[^[:space:]"?#]*)', 'gi') AS m;
$$;

CREATE OR REPLACE FUNCTION public.exercise_storage_refs_ok(p_exercise_id uuid, p_text text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT NOT EXISTS (
    SELECT 1 FROM unnest(public.exercise_storage_refs(p_text)) AS r(ref)
     WHERE p_exercise_id IS NULL
        OR r.ref !~ ('^(/storage/v1/(object|render/image)/(public|sign|authenticated)/)?'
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
  v_new text := to_jsonb(NEW)::text;
BEGIN
  IF TG_OP = 'INSERT'
     OR NEW.id IS DISTINCT FROM OLD.id
     OR public.exercise_storage_refs(v_new) IS DISTINCT FROM public.exercise_storage_refs(to_jsonb(OLD)::text)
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
  IF (SELECT auth.uid()) IS NOT NULL AND NOT public.is_content_editor()
     AND EXISTS (SELECT 1 FROM public.custom_exercises e
                  WHERE e.id = NEW.exercise_id
                    AND public.exercise_is_published(e.visibility, e.submission_status)
                    AND strpos(to_jsonb(e)::text, NEW.url) = 0) THEN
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
