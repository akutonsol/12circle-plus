-- Migration 224. Published exercise media can be bound to an immutable, server-made copy.
-- (Phase 5 storage/publishing run, 2026-12-03; review 4 RV4-1, owner item OD-43.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["224"]. Depends on 199 (199_storage_writes_need_ownership: exercise-media
-- write policies, can_write_exercise_media) and 210 (210_published_exercise_media_binding: rule 1
-- canonical references, exercise_storage_refs, exercise_storage_refs_ok, the restrictive locks).
--
-- THE PROBLEM (RV4-1, cplus-run/core/REVIEW_4_STORAGE.md). Supabase Storage checks storage.objects
-- RLS for a SIGNED upload only when the URL is signed (POST /object/upload/sign, a rolled-back probe
-- as the caller); the later PUT with the token is written over Storage's superuser connection, past
-- every policy. So an author signs an upload (x-upsert) for its own exercise's image while the
-- exercise is private, the exercise is published, and the author PUTs new bytes onto the object the
-- published row serves. 210's restrictive policies are never consulted. (storage-api behaviour read
-- from github.com/supabase/storage; UNVERIFIED ON HOSTED STORAGE.)
--
-- WHAT THIS FILE ADDS (mechanism only; every part is inert until the server copy is used):
--   1. The "published/" namespace of the exercise-media bucket is SERVER-ONLY: RESTRICTIVE policies
--      refuse every INSERT, UPDATE (overwrite, move in or out) and DELETE there for every
--      non-bypass role, whatever permissive policy 199 or a Decision-15 delta grants. Storage signs
--      an upload only after an INSERT probe under RLS passes, so NO CLIENT CAN EVER HOLD A SIGNED
--      UPLOAD URL for a published/ name -- not before publishing, not after, not an admin. Only the
--      service role (an edge function) writes there.
--   2. public.exercise_media_copies: the registry of server-made copies
--      exercise-media/published/<exercise id>/<source version>/<file> of an exercise's own object
--      exercise-media/exercises/<exercise id>/<file>. Written only by
--      register_exercise_media_copy() (service_role only), which checks that the copy exists and
--      that the source object STILL has the version the copy was taken from (Storage gives every
--      upload a fresh random version and never reuses one, so "same version before the copy and at
--      registration" means the copy holds exactly that version's bytes).
--   3. Rule 1 of 210 now also accepts a reference to a REGISTERED copy of the exercise itself:
--      exercise-media/published/<this id>/<version>/<file>. An unregistered, foreign, normalised-only
--      or other-exercise published/ reference is refused 23514 like any non-canonical one.
--
-- WHAT IT DOES NOT DO (owner item OD-43; variants under supabase/tests/local/variants/):
--   * It does not REQUIRE a published exercise to reference copies (variant od43_a). Without that
--     rule an author who never binds keeps RV4-1 open on its own exercise -- exactly as today.
--   * It is not the storage.objects trigger lock (variant od43_b, F-B), which needs two hosted facts.
--   * The copy itself is bytes in Storage, not SQL: supabase/functions/bind-exercise-media does it
--     with the service role (copy, then register). Nothing here depends on that function existing.
--   Decision-free: no Decision-15 option (D15/fallback/C/C-E) and no publishing option (G1/G2)
--   changes what this file does. Removing a published copy is the service role's (dashboard); a
--   content editor takes media down by changing the row.
--
-- Reversible: drop the three policies, the trigger-free helpers below and the table; recreate 210's
-- exercise_storage_refs_ok body (STABLE, exercises/ only, project-origin aware after R2-1) by running
-- that CREATE OR REPLACE statement ALONE -- the 210 file refuses once this body is live (IR-6).

BEGIN;

DO $order$
BEGIN
  -- Phase 5 apply-order guard (integration review IR-6): this file redefines a function migration 210
  -- (pending) defines or changes; applied before 210 it would restate rules on the wrong base.
  IF NOT (to_regprocedure('public.exercise_media_origin()') IS NOT NULL AND to_regprocedure('public.exercise_storage_refs_ok(uuid,text)') IS NOT NULL) THEN
    RAISE EXCEPTION 'migration 224 requires migration 210 (exercise_media_origin() and exercise_storage_refs_ok()) to be applied first';
  END IF;
END
$order$;

-- ── 1. published/ is server-only ─────────────────────────────────────────────
-- TO public: anon and authenticated alike. service_role and the Storage superuser bypass RLS.
-- storage.foldername() returns the folders only (no file name), so [1] is the first folder.
DROP POLICY IF EXISTS "exercise-media published copies are server-only (upload)" ON storage.objects;
CREATE POLICY "exercise-media published copies are server-only (upload)" ON storage.objects
  AS RESTRICTIVE FOR INSERT TO public
  WITH CHECK (bucket_id IS DISTINCT FROM 'exercise-media'
              OR (storage.foldername(name))[1] IS DISTINCT FROM 'published');

DROP POLICY IF EXISTS "exercise-media published copies are server-only (overwrite, move)" ON storage.objects;
CREATE POLICY "exercise-media published copies are server-only (overwrite, move)" ON storage.objects
  AS RESTRICTIVE FOR UPDATE TO public
  USING (bucket_id IS DISTINCT FROM 'exercise-media'
         OR (storage.foldername(name))[1] IS DISTINCT FROM 'published')
  WITH CHECK (bucket_id IS DISTINCT FROM 'exercise-media'
              OR (storage.foldername(name))[1] IS DISTINCT FROM 'published');

DROP POLICY IF EXISTS "exercise-media published copies are server-only (delete)" ON storage.objects;
CREATE POLICY "exercise-media published copies are server-only (delete)" ON storage.objects
  AS RESTRICTIVE FOR DELETE TO public
  USING (bucket_id IS DISTINCT FROM 'exercise-media'
         OR (storage.foldername(name))[1] IS DISTINCT FROM 'published');

-- ── 2. the registry of server-made copies ────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.exercise_media_copies (
  name           text PRIMARY KEY,   -- published/<exercise id>/<source version>/<file>
  exercise_id    uuid NOT NULL REFERENCES public.custom_exercises(id) ON DELETE CASCADE,
  source_name    text NOT NULL,      -- exercises/<exercise id>/<file>
  source_version text NOT NULL,
  bound_by       uuid,               -- the signed-in user the server copied for (audit only)
  created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_exercise_media_copies_exercise ON public.exercise_media_copies (exercise_id);
ALTER TABLE public.exercise_media_copies ENABLE ROW LEVEL SECURITY;
-- No policies: nobody but the service role (BYPASSRLS) and the definer functions below reads or
-- writes it. Hosted default privileges grant every new public table to anon/authenticated; take
-- that back so a future permissive policy cannot silently open it.
REVOKE ALL ON public.exercise_media_copies FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.exercise_media_copies TO service_role;

-- Is p_name (an exercise-media object name) a registered copy of exercise p_exercise_id?
-- Called from rule 1 (210's triggers run as the caller), so definer + granted to authenticated.
CREATE OR REPLACE FUNCTION public.exercise_media_copy_registered(p_exercise_id uuid, p_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM public.exercise_media_copies c
                  WHERE c.name = p_name AND c.exercise_id = p_exercise_id);
$$;
REVOKE ALL ON FUNCTION public.exercise_media_copy_registered(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.exercise_media_copy_registered(uuid, text) TO authenticated, service_role;

-- The current version of an exercise-media object (null: no such object). Service role only:
-- the bind function reads it BEFORE copying and passes it to the registration below.
CREATE OR REPLACE FUNCTION public.exercise_media_object_version(p_name text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT o.version FROM storage.objects o
   WHERE o.bucket_id = 'exercise-media' AND o.name = p_name AND o.archived_at IS NULL
   LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.exercise_media_object_version(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.exercise_media_object_version(text) TO service_role;

-- Register a copy the server has just made. Service role only. Refuses (and registers nothing):
--   22023  a name that is not exercises/<id>/<file> -> published/<id>/<p_source_version>/<file>
--          for the same exercise and the same file, or a version that is not a plain token;
--   P0002  no such exercise;
--   55000  the copy does not exist, the source does not exist, or the source's version is no longer
--          p_source_version (it was overwritten around the copy: the copy may hold other bytes;
--          delete it and copy again);
--   23505  the name is already registered for a different source.
-- Registering the same copy twice returns its name (idempotent retry).
CREATE OR REPLACE FUNCTION public.register_exercise_media_copy(
  p_exercise_id uuid, p_source_name text, p_source_version text, p_dest_name text, p_bound_by uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_file text;
  v_prev public.exercise_media_copies%ROWTYPE;
BEGIN
  IF p_exercise_id IS NULL OR p_source_version IS NULL
     OR p_source_version !~ '^[A-Za-z0-9-]{1,64}$'
     OR p_source_name IS NULL
     OR p_source_name !~ ('^exercises/' || p_exercise_id::text || '/[A-Za-z0-9][A-Za-z0-9._-]{0,254}$') THEN
    RAISE EXCEPTION 'register_exercise_media_copy: source must be exercises/%/<file> and the version a plain token', p_exercise_id
      USING ERRCODE = '22023';
  END IF;
  v_file := substring(p_source_name from '[^/]+$');
  IF p_dest_name IS DISTINCT FROM ('published/' || p_exercise_id::text || '/' || p_source_version || '/' || v_file) THEN
    RAISE EXCEPTION 'register_exercise_media_copy: the copy must be published/%/%/%', p_exercise_id, p_source_version, v_file
      USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.custom_exercises e WHERE e.id = p_exercise_id) THEN
    RAISE EXCEPTION 'register_exercise_media_copy: no exercise %', p_exercise_id USING ERRCODE = 'P0002';
  END IF;
  IF public.exercise_media_object_version(p_dest_name) IS NULL THEN
    RAISE EXCEPTION 'register_exercise_media_copy: % has not been copied', p_dest_name USING ERRCODE = '55000';
  END IF;
  IF public.exercise_media_object_version(p_source_name) IS DISTINCT FROM p_source_version THEN
    RAISE EXCEPTION 'register_exercise_media_copy: % changed while it was copied', p_source_name USING ERRCODE = '55000';
  END IF;
  SELECT * INTO v_prev FROM public.exercise_media_copies WHERE name = p_dest_name;
  IF FOUND THEN
    IF v_prev.exercise_id = p_exercise_id AND v_prev.source_name = p_source_name
       AND v_prev.source_version = p_source_version THEN
      RETURN p_dest_name;
    END IF;
    RAISE EXCEPTION 'register_exercise_media_copy: % is registered for another source', p_dest_name USING ERRCODE = '23505';
  END IF;
  INSERT INTO public.exercise_media_copies(name, exercise_id, source_name, source_version, bound_by)
  VALUES (p_dest_name, p_exercise_id, p_source_name, p_source_version, p_bound_by);
  RETURN p_dest_name;
END $$;
REVOKE ALL ON FUNCTION public.register_exercise_media_copy(uuid, text, text, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.register_exercise_media_copy(uuid, text, text, text, uuid) TO service_role;

-- ── 3. rule 1 accepts a registered copy of the exercise itself ─────────────────
-- 210's body (own origin or relative, via exercise_storage_ref_path), plus the published/
-- alternative. STABLE (it reads the registry and the origin).
-- A reference that only the normalised copy shows still carries the "normalised-only:" prefix
-- (exercise_storage_refs) and matches neither pattern.
CREATE OR REPLACE FUNCTION public.exercise_storage_refs_ok(p_exercise_id uuid, p_text text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT NOT EXISTS (
    SELECT 1 FROM unnest(public.exercise_storage_refs(p_text)) AS r(ref)
         CROSS JOIN LATERAL (SELECT coalesce(public.exercise_storage_ref_path(r.ref), '') AS path) x
     WHERE p_exercise_id IS NULL
        OR NOT (
             x.path ~ ('^(/storage/v1/(object|render/image)/(public|sign|authenticated)/|/)?'
                       || 'exercise-media/exercises/' || p_exercise_id::text
                       || '/[A-Za-z0-9][A-Za-z0-9._-]{0,254}$')
          OR (x.path ~ ('^(/storage/v1/(object|render/image)/(public|sign|authenticated)/|/)?'
                        || 'exercise-media/published/' || p_exercise_id::text
                        || '/[A-Za-z0-9-]{1,64}/[A-Za-z0-9][A-Za-z0-9._-]{0,254}$')
              AND public.exercise_media_copy_registered(
                    p_exercise_id, substring(x.path from 'exercise-media/(published/.*)$')))));
$$;

COMMIT;
