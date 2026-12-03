-- VARIANT od43_b -- "trigger lock" (review 4 fix sketch F-B): a row trigger on storage.objects
-- refuses superuser writes onto names a published exercise serves.
-- NOT A MIGRATION. NOT NUMBERED. Applied only by storage_signed_upload_220_replay.sh --variant b
-- (or ab) to a LOOPBACK scratch replay. OWNER ITEM OD-43 (RV4-1), alternative (b); alternative (a)
-- is variants/od43_a_require_bound_copies.sql. Body identical to the Phase 4 draft
-- cplus-run/designs/sql/PROV_STORAGE_OBJECTS_LOCK_TRIGGER.sql; requires migration 210.
--
-- DEPENDS ON TWO HOSTED FACTS (UNVERIFIED ON HOSTED STORAGE) -- the harness measures all three
-- outcomes of the first and both of the second:
--   1. a user-defined trigger on storage.objects can be created, survives Storage's own schema
--      migrations, and FIRES for the writes Storage makes over its superuser connection
--      (model "notrig" = it does not: the signed PUT lands; this variant then closes nothing);
--   2. what request.jwt.claims those writes carry -- none/service_role (model "trig-none": every
--      signed write onto a locked name is refused, a content editor's too) or the signer's
--      (model "trig-signer": the author is refused, a content editor is allowed).
-- Maintenance switch: SET LOCAL app.media_maintenance = 'on' (dashboard/psql only).
BEGIN;
CREATE OR REPLACE FUNCTION public.storage_objects_keep_published_media()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
-- PROV-STORAGE-OBJECTS-LOCK-TRIGGER
BEGIN
  IF current_setting('app.media_maintenance', true) = 'on' THEN
    RETURN coalesce(NEW, OLD);
  END IF;
  IF (TG_OP IN ('UPDATE', 'DELETE') AND OLD.bucket_id = 'exercise-media'
        AND public.exercise_media_object_locked(OLD.name))
     OR (TG_OP IN ('INSERT', 'UPDATE') AND NEW.bucket_id = 'exercise-media'
        AND public.exercise_media_object_locked(NEW.name)) THEN
    IF NOT ((SELECT auth.uid()) IS NOT NULL AND public.is_content_editor()) THEN
      RAISE EXCEPTION 'exercise-media: % is served by a published exercise', coalesce(NEW.name, OLD.name)
        USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN coalesce(NEW, OLD);
END $$;
REVOKE ALL ON FUNCTION public.storage_objects_keep_published_media() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS zz_keep_published_media ON storage.objects;
CREATE TRIGGER zz_keep_published_media BEFORE INSERT OR UPDATE OR DELETE ON storage.objects
  FOR EACH ROW EXECUTE FUNCTION public.storage_objects_keep_published_media();
COMMIT;
