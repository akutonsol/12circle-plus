#!/usr/bin/env bash
# Mutation check for migrations 205-207 against scoring_evidence_205_207_replay.sql. LOCAL ONLY.
# Each mutant removes ONE guard from a scratch copy of the committed migration text (the pattern
# must match exactly once, or the mutant is reported NOT-APPLIED), applies it to a throwaway copy
# of $QAX_DB (which must already be built through 207), and runs the harness. A mutant is KILLED
# when at least one harness row FAILs. The committed migration files are never modified.
#
#   QAX_DB=<db built through 207> scoring_evidence_205_207_mutations.sh
#   exit 0 every mutant killed   1 a mutant survived or did not apply   2 a credential is set   3 no server
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:?set QAX_DB to a replay built through 207}"; MUT="${DB}_mut_$$"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER" >&2; exit 3; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"; "${PSQL[@]}" -c "drop database if exists $MUT" postgres >/dev/null 2>&1' EXIT
cat > "$TMP/mutate.py" <<'PY'
import sys,os
W=sys.argv[2]
M={
'M01_205_insert_attendance':('205',"    IF NEW.checked_in_at IS NOT NULL OR NEW.status IS NOT DISTINCT FROM 'attended' THEN","    IF false THEN"),
'M02_205_update_attendance':('205',"  IF NEW.checked_in_at IS DISTINCT FROM OLD.checked_in_at\n  OR (NEW.status","  IF false AND (NEW.status"),
'M03_205_host_self':('205',"    IF v_uid = OLD.user_id\n       OR NOT EXISTS","    IF NOT EXISTS"),
'M04_205_status_only':('205',"\n  OR (NEW.status IS NOT DISTINCT FROM 'attended') <> (OLD.status IS NOT DISTINCT FROM 'attended') THEN"," THEN"),
'M05_206_selfcall':('206',"    IF NEW.client_id IS NOT DISTINCT FROM NEW.coach_id THEN","    IF false THEN"),
'M06_206_slot':('206',"      IF NEW.availability_slot_id IS NULL THEN","      IF false THEN"),
'M07_206_scheduled':('206',"      IF NEW.status IS DISTINCT FROM 'scheduled' THEN","      IF false THEN"),
'M08_206_parties':('206',"  IF NEW.client_id IS DISTINCT FROM OLD.client_id\n  OR NEW.coach_id  IS DISTINCT FROM OLD.coach_id THEN","  IF false THEN"),
'M09_206_client_status':('206',"     AND NEW.status IS DISTINCT FROM 'cancelled' THEN","     AND false THEN"),
'M10_207_insert_completed':('207',"    IF NEW.status IS NOT DISTINCT FROM 'completed' THEN","    IF false THEN"),
'M11_207_workout_id':('207',"  IF NEW.workout_id IS DISTINCT FROM OLD.workout_id THEN","  IF false THEN"),
'M12_207_completed_at':('207',"    NEW.completed_at     := now();\n","\n"),
'M13_207_clamp':('207',"    NEW.duration_seconds := LEAST(GREATEST(COALESCE(NEW.duration_seconds, 0), 0),\n                                  GREATEST(floor(extract(epoch FROM now() - OLD.started_at)), 0)::int);","    NULL;"),
'M14_207_freeze':('207',"      NEW.duration_seconds := OLD.duration_seconds;","      NULL;"),
'M15_207_insert_started':('207',"    NEW.started_at   := now();\n","\n"),
'M16_207_update_started':('207',"  NEW.started_at := OLD.started_at;\n","\n"),
'M17_207_freeze_completed_at':('207',"    NEW.completed_at := OLD.completed_at;\n","\n"),
'M18_207_insert_completed_at':('207',"    NEW.completed_at := NULL;\n","\n"),
}
name=sys.argv[1]
if name=='list': print(' '.join(M)); sys.exit()
num,a,b=M[name]
f=[x for x in os.listdir(W) if x.startswith(num+'_')][0]
s=open(os.path.join(W,f)).read()
if s.count(a)!=1: sys.exit(3)
sys.stdout.write(s.replace(a,b))
PY
bad=0; n=0
for m in $(python3 "$TMP/mutate.py" list x); do
  n=$((n+1))
  "${PSQL[@]}" -c "drop database if exists $MUT" -c "create database $MUT template $DB" postgres >/dev/null 2>&1 || { echo "COPY-FAILED|$m"; bad=1; continue; }
  python3 "$TMP/mutate.py" "$m" "$REPO/supabase/migrations" > "$TMP/$m.sql" || { echo "NOT-APPLIED|$m"; bad=1; continue; }
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$TMP/$m.sql" "$MUT" >/dev/null 2>&1 || { echo "NOT-APPLIED|$m (apply failed)"; bad=1; continue; }
  out=$(QAX_DB=$MUT bash "$HERE/scoring_evidence_205_207_replay.sh" 2>&1)
  k=$(grep '^FAIL|' <<<"$out" | cut -d'|' -f2 | cut -c1-3 | tr '
' ' ')
  if [[ -n "$k" ]]; then echo "KILLED|$m|$k"; else echo "SURVIVED|$m"; bad=1; fi
done
(( n >= 18 )) || { echo "TOO-FEW|$n mutants" >&2; exit 1; }
(( bad == 0 )) && echo "ALL $n MUTANTS KILLED"
exit $bad
