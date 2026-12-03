#!/usr/bin/env bash
# Mutation check for migrations 220-223 against exercise_identity_220_223_replay.sql. LOCAL ONLY.
# Each mutant removes or weakens ONE rule in a scratch copy of the committed migration text (every
# pattern must match exactly once, or the mutant is reported NOT-APPLIED), applies it to a throwaway
# copy of $QAX_DB (which must already be built through 223 by the replay's --build, so the legacy
# fixture is present), and runs the harness. A mutant is KILLED when at least one harness row FAILs.
# The committed migration files are never modified, and the harness never re-applies a migration.
#
#   QAX_DB=<db built through 223> exercise_identity_220_223_mutations.sh
#   exit 0 every mutant killed   1 a mutant survived or did not apply   2 a credential is set   3 no server
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:?set QAX_DB to a replay built through 223}"; MUT="${DB}_mut_$$"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER" >&2; exit 3; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"; "${PSQL[@]}" -c "drop database if exists $MUT" postgres >/dev/null 2>&1' EXIT
cat > "$TMP/mutate.py" <<'PY'
import sys,os
W=sys.argv[2]
M={
'M01_220_exact_ambiguity':('220',[("IF coalesce(cardinality(v_ids), 0) = 1 THEN\n    RETURN QUERY SELECT v_ids[1], 'exact'","IF coalesce(cardinality(v_ids), 0) >= 1 THEN\n    RETURN QUERY SELECT v_ids[1], 'exact'")]),
'M02_220_no_normalised_tier':('220',[("     AND public.exercise_name_key(ce.name) = public.exercise_name_key(p_name);","     AND false;")]),
'M03_220_drop_writer_key':('220',[("  IF NEW.library_exercise_id IS NOT NULL\n     AND (TG_OP = 'INSERT' OR","  IF false\n     AND (TG_OP = 'INSERT' OR")]),
'M04_220_ignore_exercise_id':('220',[("  NEW.library_exercise_id := public.resolve_library_exercise_ref(NEW.exercise_id, NEW.exercise_name);","  NEW.library_exercise_id := public.resolve_library_exercise(NEW.exercise_name);")]),
'M05_220_pr_resave_guard':('220',[("  if TG_OP = 'UPDATE' and NEW.weight_kg is not distinct from OLD.weight_kg","  if false and NEW.weight_kg is not distinct from OLD.weight_kg")]),
'M06_220_pr_legacy_union':('220',[("       and (library_exercise_id = NEW.library_exercise_id\n            or (library_exercise_id is null and exercise_name = NEW.exercise_name));","       and library_exercise_id = NEW.library_exercise_id;")]),
'M07_220_pr_by_name':('220',[("  if NEW.library_exercise_id is not null then\n    -- 220: the same exercise by key","  if false then\n    -- 220: the same exercise by key")]),
'M08_220_pr_flag_by_name':('220',[("  if NEW.library_exercise_id is not null then\n    select supports_pr_tracking","  if false then\n    select supports_pr_tracking")]),
'M09_220_prescription_trigger':('220',[("  NEW.exercises := public.exercise_prescriptions_with_keys(NEW.exercises);","  NULL;")]),
'M10_220_overwrite_existing_id':('220',[("    IF jsonb_typeof(e) = 'object'\n       AND nullif(btrim(coalesce(e->>'exercise_id', '')), '') IS NULL THEN","    IF jsonb_typeof(e) = 'object' THEN")]),
'M11_220_generator_no_key':('220',[("           'exercise_id', public.resolve_library_exercise(x.ex)::text,","           'exercise_id', null::text,")]),
'M12_220_coverage_gate':('220',[("  IF auth.uid() IS NOT NULL AND NOT public.is_admin() THEN","  IF false THEN")]),
'M13_221_gate_status':('221',[("  IF (NEW.content_status IN ('approved', 'published')\n        AND NEW.content_status IS DISTINCT FROM OLD.content_status)\n     OR (NEW.human_reviewed","  IF (NEW.human_reviewed")]),
'M14_221_gate_reviewed':('221',[("     OR (NEW.human_reviewed AND NOT OLD.human_reviewed)\n",""),("  IF (NEW.content_status IN ('approved', 'published')\n        AND NEW.content_status IS DISTINCT FROM OLD.content_status)\n","  IF (NEW.content_status IN ('approved', 'published')\n        AND NEW.content_status IS DISTINCT FROM OLD.content_status)\n")]),
'M15_221_gate_reviewer':('221',[("     OR NEW.last_reviewed_by IS DISTINCT FROM OLD.last_reviewed_by\n     OR NEW.last_reviewed_at IS DISTINCT FROM OLD.last_reviewed_at THEN"," THEN")]),
'M16_221_gate_insert':('221',[("    IF NEW.content_status IN ('approved', 'published') OR NEW.human_reviewed\n       OR NEW.last_reviewed_by IS NOT NULL OR NEW.last_reviewed_at IS NOT NULL THEN","    IF false THEN")]),
'M17_221_gate_service_role':('221',[("  IF current_user NOT IN ('authenticated', 'anon', 'service_role') THEN","  IF current_user NOT IN ('authenticated', 'anon') THEN")]),
'M18_221_editor_only':('221',[("  IF v_uid IS NULL OR NOT public.is_content_editor() THEN","  IF v_uid IS NULL THEN")]),
'M19_221_no_decision_row':('221',[("  INSERT INTO exercise_review_decisions\n","  PERFORM 1; /*\n"),("  RETURNING id INTO v_decision;\n","  */\n")]),
'M20_221_changed_since':('221',[("THEN 'reviewed_changed_since' ELSE 'reviewed' END","THEN 'reviewed' ELSE 'reviewed' END")]),
'M21_221_readiness_gate':('221',[("  IF auth.uid() IS NOT NULL AND NOT public.is_content_editor() THEN\n    RAISE EXCEPTION 'exercise_content_readiness: content","  IF false THEN\n    RAISE EXCEPTION 'exercise_content_readiness: content")]),
'M22_222_no_unique_index':('222',[("CREATE UNIQUE INDEX IF NOT EXISTS uq_custom_exercises_platform_slug\n  ON public.custom_exercises (slug) WHERE coach_id IS NULL;","DROP INDEX IF EXISTS public.uq_custom_exercises_platform_slug;")]),
'M23_222_no_slug_check':('222',[("ALTER TABLE public.custom_exercises ADD CONSTRAINT custom_exercises_platform_slug_present\n  CHECK (coach_id IS NOT NULL OR (slug IS NOT NULL AND btrim(slug) <> ''));","")]),
'M24_223_view_unscoped':('223',[("   WHERE public.exercise_readable(id)\n      OR public.is_content_editor()\n      OR current_user NOT IN ('authenticated', 'anon');",";")]),
'M25_223_no_team_arm':('223',[("      or (ce.visibility = 'team' and ce.coach_id in (","      or (false and ce.coach_id in (")]),
'M26_223_rank_unfiltered':('223',[("  where public.exercise_readable(e.id) or public.is_content_editor() or auth.uid() is null\n","")]),
'M27_223_graph_node':('223',[("      and (v.see_all or public.exercise_readable(p_exercise_id))\n","")]),
'M28_223_graph_edges':('223',[("        and (v.see_all or tn.node_type <> 'exercise' or tn.ref_id is null\n             or public.exercise_readable(tn.ref_id))), '[]'::jsonb)","), '[]'::jsonb)")]),
'M29_223_validate_week':('223',[("      continue when not (v_all or public.exercise_readable(xid));\n","")]),
'M30_223_view_no_service':('223',[("      OR public.is_content_editor()\n      OR current_user NOT IN ('authenticated', 'anon');","      OR public.is_content_editor();")]),
'M31_223_policy':('223',[("  FOR SELECT TO authenticated USING (public.exercise_readable(id));","  FOR SELECT TO authenticated USING (visibility = 'global' AND submission_status = 'approved');")]),
}
name=sys.argv[1]
if name=='list': print(' '.join(M)); sys.exit()
num,pairs=M[name]
f=[x for x in os.listdir(W) if x.startswith(num+'_')][0]
s=open(os.path.join(W,f)).read()
for a,b in pairs:
    if s.count(a)!=1: sys.exit(3)
    s=s.replace(a,b)
sys.stdout.write(s)
PY
bad=0; n=0
for m in $(python3 "$TMP/mutate.py" list x); do
  n=$((n+1))
  "${PSQL[@]}" -c "drop database if exists $MUT" -c "create database $MUT template $DB" postgres >/dev/null 2>&1 || { echo "COPY-FAILED|$m"; bad=1; continue; }
  python3 "$TMP/mutate.py" "$m" "$REPO/supabase/migrations" > "$TMP/$m.sql" || { echo "NOT-APPLIED|$m"; bad=1; continue; }
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$TMP/$m.sql" "$MUT" >/dev/null 2>&1 || { echo "NOT-APPLIED|$m (apply failed)"; bad=1; continue; }
  out=$(QAX_DB=$MUT MIN_RESULTS=1 bash "$HERE/exercise_identity_220_223_replay.sh" 2>&1)
  k=$(grep '^FAIL|' <<<"$out" | cut -d'|' -f2 | tr '\n' ' ')
  if [[ -n "$k" ]]; then echo "KILLED|$m|$k"; elif grep -q 'PSQL-ERROR' <<<"$out"; then echo "ERROR|$m (harness error)"; bad=1; else echo "SURVIVED|$m"; bad=1; fi
done
(( n >= 31 )) || { echo "TOO-FEW|$n mutants" >&2; exit 1; }
(( bad == 0 )) && echo "ALL $n MUTANTS KILLED"
exit $bad
