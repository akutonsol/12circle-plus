-- Migration 222. A platform exercise's slug is unique and present: the portable exercise key.
-- (OD-34 / D-APP-7 foundation; REPORT_APP §7 "slug unique in practice but not enforced".)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["222"]. Depends on 057 (custom_exercises.slug), 062
-- (uq_custom_exercises_coach_slug on (coach_id, slug)), 063 (seed_exercise upserts a platform
-- row by slug with coach_id NULL), 071 (slug backfill). Kept SEPARATE from 220/221 so it can be
-- held back on its own.
--
-- THE GAP
--   062 scoped slug uniqueness to (coach_id, slug). A unique index treats NULLs as distinct, so
--   for platform rows (coach_id IS NULL -- every seeded exercise) nothing is unique: two platform
--   rows may share a slug, and seed_exercise's `... where slug = v_slug and coach_id is not
--   distinct from NULL limit 1` would then update an arbitrary one of them. Ids differ per
--   environment (gen_random_uuid()), so the slug is the only key that names the same platform
--   exercise everywhere (220's header) -- and only if it is unique.
--
-- THE PROOF FIRST
--   Before anything is created the migration counts, among platform rows, (a) slugs held by more
--   than one row and (b) rows with a NULL/blank slug. If either is non-zero it RAISES, naming up
--   to 20 offenders, and creates nothing: the owner decides how duplicates merge (OD-34), this
--   migration does not. On the seeded library both counts are 0 (621 rows, 621 distinct slugs).
--
-- THE RULE
--   * unique index uq_custom_exercises_platform_slug ON (slug) WHERE coach_id IS NULL;
--   * CHECK custom_exercises_platform_slug_present: coach_id IS NOT NULL OR slug is non-blank.
--   Coach rows keep 062's per-coach uniqueness; a coach's copy may share a platform slug (making
--   slugs globally unique across coaches is a separate owner decision, OD-34).
--
-- Reversible: DROP INDEX public.uq_custom_exercises_platform_slug;
--             ALTER TABLE public.custom_exercises DROP CONSTRAINT custom_exercises_platform_slug_present;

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
  RAISE NOTICE '222 proof: % duplicated platform slugs, % platform rows without a slug', v_dupes, v_blank;
  IF v_dupes > 0 OR v_blank > 0 THEN
    RAISE EXCEPTION '222 refused: platform exercise slugs are not unique/present (duplicates: %; blank: %)',
      coalesce(v_list, 'none'), v_blank
      USING HINT = 'Merging duplicate platform exercises is an owner decision (OD-34); nothing was changed.';
  END IF;
END
$proof$;

CREATE UNIQUE INDEX IF NOT EXISTS uq_custom_exercises_platform_slug
  ON public.custom_exercises (slug) WHERE coach_id IS NULL;

ALTER TABLE public.custom_exercises DROP CONSTRAINT IF EXISTS custom_exercises_platform_slug_present;
ALTER TABLE public.custom_exercises ADD CONSTRAINT custom_exercises_platform_slug_present
  CHECK (coach_id IS NOT NULL OR (slug IS NOT NULL AND btrim(slug) <> ''));

COMMIT;
