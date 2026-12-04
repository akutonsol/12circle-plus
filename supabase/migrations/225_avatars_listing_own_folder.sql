-- Migration 225. The avatars bucket can no longer be LISTED by anyone: each user reads only the
-- object rows of its own folder. Avatars are still shown to everyone through their public URLs.
-- (Phase 5 storage/publishing run, 2026-12-03; review 4 RV4-6, P3; draft
-- cplus-run/designs/sql/PROV_AVATARS_LISTING_OWN_FOLDER.sql adopted unchanged.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["225"]. Depends on 043 (043_avatars_bucket: the bucket and its policies).
--
-- THE DEFECT (supabase/tests/local/storage_access_225_226_replay.sh, FAIL rows on 000-224)
--   043's "avatars read" is FOR SELECT TO public USING (bucket_id = 'avatars'): anon, and every
--   signed-in user, can LIST the whole bucket through Storage's list API and read every object row.
--   The folder names are user ids, so it enumerates every account id that ever set a photo (with
--   upload timestamps and object metadata).
--
-- THE RULE: SELECT on avatars only in the caller's own <uid>/ folder -- needed by the app's own
-- upload (upsert:true, whose ON CONFLICT DO UPDATE ... RETURNING reads the caller's row).
-- Nothing in the app lists avatars or signs avatar URLs: it uploads <uid>/avatar.<ext>
-- (personal_info_screen.dart) and every screen shows avatars through getPublicUrl, the PUBLIC
-- object route, which Storage serves for a public bucket without consulting a SELECT policy.
-- Decision-free: the bucket stays public and every avatar URL keeps working.
--
-- UNVERIFIED ON HOSTED STORAGE (an authorized hosted check must confirm, the shim has no
-- storage-api):
--   * GET /storage/v1/object/public/avatars/<uid>/avatar.jpg still serves, as anon and as another
--     signed-in user;
--   * POST /storage/v1/object/list/avatars as anon returns [], and as a user only its own folder;
--   * the app's avatar upload (upsert:true) succeeds for a first and a repeat upload.
--
-- Reversible: drop "avatars read own folder" and recreate 043's "avatars read".

BEGIN;
DROP POLICY IF EXISTS "avatars read" ON storage.objects;
DROP POLICY IF EXISTS "avatars read own folder" ON storage.objects;
CREATE POLICY "avatars read own folder" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'avatars' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);
COMMIT;
