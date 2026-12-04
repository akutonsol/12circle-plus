-- Migration 229. A platform exercise's slug is unique: the portable exercise key.
-- (OD-34 / D-APP-7 foundation; REPORT_APP §7 "slug unique in practice but not enforced".)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["229"]. Depends on 057 (custom_exercises.slug), 062
-- (uq_custom_exercises_coach_slug on (coach_id, slug)), 063 (seed_exercise upserts a platform
-- row by slug with coach_id NULL), 071 (slug backfill). Kept SEPARATE from 227/228 so it can be
-- held back on its own.
--
-- THE GAP
--   062 scoped slug uniqueness to (coach_id, slug). A unique index treats NULLs as distinct, so
--   for platform rows (coach_id IS NULL -- every seeded exercise) nothing is unique: two platform
--   rows may share a slug, and seed_exercise's `... where slug = v_slug and coach_id is not
--   distinct from NULL limit 1` would then update an arbitrary one of them. Ids differ per
--   environment (gen_random_uuid()), so the slug is the only key that names the same platform
--   exercise everywhere (227's header) -- and only if it is unique.
--
-- THE PROOF FIRST
--   Before anything is created the migration counts, among platform rows, slugs held by more
--   than one row. If any exist it RAISES, naming up to 20, and creates nothing: the owner decides
--   how duplicates merge (OD-34), this migration does not. It also REPORTS (does not refuse) rows
--   with a NULL/blank slug. On the seeded library both counts are 0 (621 rows, 621 distinct slugs).
--
-- THE RULE
--   * unique index uq_custom_exercises_platform_slug ON (slug) WHERE coach_id IS NULL.
--   A platform row may still have NO slug (a NULL is not a duplicate): requiring one would refuse
--   writers that exist today (e.g. storage_publish_210_replay.sql's platform fixture) and is left
--   to the owner with the rest of OD-34 (NEW-EXERCISE-SLUG-REQUIRED).
--   Coach rows keep 062's per-coach uniqueness; a coach's copy may share a platform slug (making
--   slugs globally unique across coaches is a separate owner decision, OD-34).
--
-- Reversible: DROP INDEX public.uq_custom_exercises_platform_slug;

BEGIN;

DO $proof$
DECLARE
  v_dupes int; v_blank int; v_list text;
BEGIN
  SELECT count(*), string_agg(slug || ' x' || n, ', ' ORDER BY slug)
    INTO v_dupes, v_list
    FROM (SELECT slug, count(*) AS n FROM public.custom_exercises
           WHERE coach_id IS NULL AND slug IS NOT NULL AND btrim(slug) <> ''
           GROUP BY slug HAVING count(*) > 1 ORDER BY slug LIMIT 20) d;
  SELECT count(*) INTO v_blank FROM public.custom_exercises
   WHERE coach_id IS NULL AND (slug IS NULL OR btrim(slug) = '');
  RAISE NOTICE '229 proof: % duplicated platform slugs, % platform rows without a slug', v_dupes, v_blank;
  IF v_dupes > 0 THEN
    RAISE EXCEPTION '229 refused: platform exercise slugs are not unique (duplicates: %)',
      coalesce(v_list, 'none')
      USING HINT = 'Merging duplicate platform exercises is an owner decision (OD-34); nothing was changed.';
  END IF;
END
$proof$;

CREATE UNIQUE INDEX IF NOT EXISTS uq_custom_exercises_platform_slug
  ON public.custom_exercises (slug) WHERE coach_id IS NULL;

COMMIT;
