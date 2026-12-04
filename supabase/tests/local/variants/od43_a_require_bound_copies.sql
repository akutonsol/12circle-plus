-- VARIANT od43_a -- "copy-on-publish": a published exercise serves only server-made copies.
-- NOT A MIGRATION. NOT NUMBERED. Applied only by storage_signed_upload_224_replay.sh --variant a
-- (or ab) to a LOOPBACK scratch replay. OWNER ITEM OD-43 (RV4-1): this is alternative (a); the
-- trigger lock is variants/od43_b_storage_objects_lock_trigger.sql. Requires migration 224.
--
-- RULE. While an exercise is PUBLISHED (210: visibility 'global' and submission_status pending or
-- approved), every storage reference its row carries -- and every exercise_media row of it --
-- must be a REGISTERED server copy, exercise-media/published/<id>/<version>/<file> (migration 224).
-- Checked for every caller with a user (authors, coaches, content editors, admins alike; a signed
-- upload URL is a bearer token, so an editor's is no different) when the row is inserted published,
-- enters the published state, or changes its references while published. The service role and
-- migrations (no user) are not checked; legacy published rows are listed by the read-only audit
-- (cplus-run/designs/sql/AUDIT_PUBLISHED_EXERCISE_MEDIA.sql), not blocked until they change.
--
-- WHY IT CLOSES RV4-1 WITHOUT ANY HOSTED ASSUMPTION ABOUT TRIGGERS. Storage signs an upload only
-- after an INSERT probe as the caller under RLS passes; migration 224 makes published/ refuse every
-- INSERT/UPDATE for every non-bypass role, so no signed upload URL can ever exist for a name a
-- published row serves. A URL signed earlier for exercises/<id>/<file> still lands -- on an object
-- no published row references. This holds whether or not hosted Storage fires storage.objects
-- triggers for its superuser writes and whatever identity those writes carry.
--
-- WHAT IT NEEDS OUTSIDE SQL: supabase/functions/bind-exercise-media deployed (service role copy +
-- register) and an app build that binds before publishing (custom_exercise_service.dart
-- bindExerciseMedia). Without both, publishing an exercise with uploaded media is refused 23514.
-- Hosted facts to confirm on a Supabase branch (UNVERIFIED ON HOSTED STORAGE): the service-role
-- copy route (POST /storage/v1/object/copy) keeps the source object's version unchanged and gives
-- the copy its own; a signed-upload request for a published/ name is refused at signing.
--
-- Reversible: DROP the two triggers and three functions below.
BEGIN;

CREATE OR REPLACE FUNCTION public.exercise_storage_refs_bound(p_exercise_id uuid, p_text text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  -- OD43-A
  SELECT NOT EXISTS (
    SELECT 1 FROM unnest(public.exercise_storage_refs(p_text)) AS r(ref)
         CROSS JOIN LATERAL (SELECT coalesce(public.exercise_storage_ref_path(r.ref), '') AS path) x
     WHERE p_exercise_id IS NULL
        OR NOT (x.path ~ ('^(/storage/v1/(object|render/image)/(public|sign|authenticated)/|/)?'
                          || 'exercise-media/published/' || p_exercise_id::text
                          || '/[A-Za-z0-9-]{1,64}/[A-Za-z0-9][A-Za-z0-9._-]{0,254}$')
                AND public.exercise_media_copy_registered(
                      p_exercise_id, substring(x.path from 'exercise-media/(published/.*)$'))));
$$;

CREATE OR REPLACE FUNCTION public.enforce_published_media_bound()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_new text;
BEGIN
  -- OD43-A
  IF (SELECT auth.uid()) IS NULL
     OR NOT public.exercise_is_published(NEW.visibility, NEW.submission_status) THEN
    RETURN NEW;
  END IF;
  v_new := public.exercise_row_media_text(to_jsonb(NEW));
  IF TG_OP = 'INSERT'
     OR NOT public.exercise_is_published(OLD.visibility, OLD.submission_status)
     OR public.exercise_storage_refs(v_new)
        IS DISTINCT FROM public.exercise_storage_refs(public.exercise_row_media_text(to_jsonb(OLD))) THEN
    IF NOT public.exercise_storage_refs_bound(NEW.id, v_new) THEN
      RAISE EXCEPTION 'custom_exercises: a published exercise serves only server-made copies (exercise-media/published/%/...); bind the media first', NEW.id
        USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND EXISTS (
         SELECT 1 FROM public.exercise_media m
          WHERE m.exercise_id = NEW.id AND NOT public.exercise_storage_refs_bound(NEW.id, m.url)) THEN
      RAISE EXCEPTION 'custom_exercises: a media row of exercise % is not a server-made copy; bind it first', NEW.id
        USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_published_media_bound() FROM PUBLIC, anon, authenticated;

-- Sorts after 210's zz_exercise_storage_refs and zz_exercise_storage_refs_publish.
DROP TRIGGER IF EXISTS zz_exercise_storage_refs_zbound ON public.custom_exercises;
CREATE TRIGGER zz_exercise_storage_refs_zbound BEFORE INSERT OR UPDATE ON public.custom_exercises
  FOR EACH ROW EXECUTE FUNCTION public.enforce_published_media_bound();

CREATE OR REPLACE FUNCTION public.enforce_published_media_row_bound()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- OD43-A
  IF (SELECT auth.uid()) IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.custom_exercises e
                  WHERE e.id = NEW.exercise_id
                    AND public.exercise_is_published(e.visibility, e.submission_status))
     AND NOT public.exercise_storage_refs_bound(NEW.exercise_id, NEW.url) THEN
    RAISE EXCEPTION 'exercise_media: a published exercise serves only server-made copies'
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.enforce_published_media_row_bound() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS zz_exercise_media_row_zbound ON public.exercise_media;
CREATE TRIGGER zz_exercise_media_row_zbound BEFORE INSERT OR UPDATE ON public.exercise_media
  FOR EACH ROW EXECUTE FUNCTION public.enforce_published_media_row_bound();

COMMIT;
