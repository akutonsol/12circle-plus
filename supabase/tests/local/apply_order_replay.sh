#!/usr/bin/env bash
# Apply-order guard for the pending pairs that redefine one another's function (Phase 5 hardening,
# review R1-3). LOCAL EVIDENCE ONLY: builds throwaway loopback databases, never a remote one.
#
#   predecessor -> successor         the successor redefines             successor needs
#   194 -> 218   accept_coach_invite(text)                               194's function
#   205 -> 214   enforce_registration_integrity()                        138's trigger + 205's body
#   206 -> 211   coaching_calls_parties()                                206's trigger
#   207 -> 215   workout_sessions_server_lifecycle()                     207's trigger
#   209 -> 227   detect_pr_on_set_log()                                  209's body (integration IR-6)
#   210 -> 224   exercise_storage_refs_ok()                              210's exercise_media_origin()
#   216 -> 237   penalize_points()                                       216's month-aware body
#
# Each SUCCESSOR refuses to apply before its predecessor (it would leave a function no trigger calls,
# or restate rules that were never approved), and each PREDECESSOR refuses to apply once its
# successor's body is live (re-applying it would silently put the old body back and undo the fix).
# Both directions are proved by applying the real migration files out of order; the in-order chain
# and an idempotent re-run of each successor are the positive controls.
#
#   QAX_DB=<base name> apply_order_replay.sh [--through NNN]
#     builds ${QAX_DB}_ord (and one ${QAX_DB}_ordc copy at a time), drops both at the end.
#   MIGRATIONS_DIR=<dir> runs the same checks against another set of migration files (used once to
#     show the rows FAIL on the pre-fix candidate c2bf035).
#
#   exit 0 every assertion PASSed   1 an assertion FAILed   2 a credential is set
#   3 no server   6 too few results   7 build failed
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER|127.0.0.1 unreachable" >&2; exit 3; }
MIG="${MIGRATIONS_DIR:-$REPO/supabase/migrations}"
BASE="${QAX_DB:-lr}_ord"; COPY="${QAX_DB:-lr}_ordc"
THROUGH=""
[[ "${1:-}" == "--through" ]] && THROUGH="${2:?--through needs a version}"
cleanup(){ "${PSQL[@]}" -c "drop database if exists $COPY" -c "drop database if exists $BASE" postgres >/dev/null 2>&1; }
trap cleanup EXIT

file_of(){ ls "$MIG"/"$1"_*.sql 2>/dev/null | head -1; }
apply_range(){ # db from to (inclusive, by version prefix)
  local db=$1 from=$2 to=$3 f v
  for f in "$MIG"/*.sql; do
    v="$(basename "$f")"; v="${v%%_*}"
    [[ "$v" < "$from" || "$v" > "$to" ]] && continue
    "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$db" >/dev/null 2>&1 || { echo "BUILD|$(basename "$f") did not replay" >&2; exit 7; }
  done
}
fresh_copy(){ "${PSQL[@]}" -c "drop database if exists $COPY" -c "create database $COPY template $BASE" postgres >/dev/null 2>&1; }
try_apply(){ # db version -> prints 'ok' or the first ERROR line
  local out
  out=$("${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$(file_of "$2")" "$1" 2>&1) && { echo ok; return; }
  grep -m1 'ERROR' <<<"$out" | sed 's/^.*ERROR: *//' | cut -c1-140
}
q(){ "${PSQL[@]}" -c "$2" "$1" 2>&1; }
res=""
row(){ res+="$([[ $2 == 1 ]] && echo PASS || echo FAIL)|$1|$3"$'\n'; }
LAST="$(basename "$(ls "$MIG"/*.sql | tail -1)")"; LAST="${LAST%%_*}"; THROUGH="${THROUGH:-$LAST}"

# Base: shim + platform default privileges + 000-193.
"${PSQL[@]}" -c "drop database if exists $BASE" -c "create database $BASE" postgres >/dev/null 2>&1
"${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/shim.sql" "$BASE" >/dev/null 2>&1 || { echo "BUILD|shim.sql failed" >&2; exit 7; }
"${PSQL[@]}" -v ON_ERROR_STOP=1 "$BASE" >/dev/null <<'SQL' || { echo "BUILD|default privileges failed" >&2; exit 7; }
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
SQL
apply_range "$BASE" 000 193

# O01 218 before 194
fresh_copy; r=$(try_apply "$COPY" 218); n=$(q "$COPY" "select count(*) from pg_policies where tablename='coach_invites' and policyname='coaches manage invites' and with_check like '%is_coach_profile%'")
row "O01 218 refuses to apply before 194 (and changes nothing)" $([[ $r == *"requires migration 194"* && $n == 0 ]] && echo 1 || echo 0) "$r; 218_policy_rows=$n"

apply_range "$BASE" 194 204
# O02 214 before 205
fresh_copy; r=$(try_apply "$COPY" 214); n=$(q "$COPY" "select count(*) from pg_proc where proname='enforce_registration_integrity' and prosrc like '%is_free%'")
row "O02 214 refuses to apply before 205 (and changes nothing)" $([[ $r == *"requires migration 205"* && $n == 0 ]] && echo 1 || echo 0) "$r; 214_bodies=$n"

apply_range "$BASE" 205 205
# O03 211 before 206
fresh_copy; r=$(try_apply "$COPY" 211); n=$(q "$COPY" "select count(*) from pg_proc where proname='coaching_calls_parties'")
row "O03 211 refuses to apply before 206 (no trigger-less function left behind)" $([[ $r == *"requires migration 206"* && $n == 0 ]] && echo 1 || echo 0) "$r; functions=$n"

apply_range "$BASE" 206 206
# O04 215 before 207
fresh_copy; r=$(try_apply "$COPY" 215); n=$(q "$COPY" "select count(*) from pg_proc where proname='workout_sessions_server_lifecycle'")
row "O04 215 refuses to apply before 207 (no trigger-less function left behind)" $([[ $r == *"requires migration 207"* && $n == 0 ]] && echo 1 || echo 0) "$r; functions=$n"

# O05 positive: the whole chain applies in order.
# O11-O13 (integration review IR-6): on the way, just BEFORE each predecessor is applied, its Phase 5
# successor refuses to apply on a copy (227 needs 209's PR body, 224 needs 210's exercise_media_origin,
# 237 needs 216's month-aware penalize_points).
check_req(){ # id succ pred fn
  fresh_copy; local r; r=$(try_apply "$COPY" "$2")
  row "$1 $2 refuses to apply before $3 ($4)" $([[ $r == *"requires migration $3"* ]] && echo 1 || echo 0) "$r"
}
ok=1; for f in "$MIG"/*.sql; do v="$(basename "$f")"; v="${v%%_*}"; [[ "$v" < 207 || "$v" > "$THROUGH" ]] && continue
  if [[ "$THROUGH" > 236 ]]; then
    case "$v" in
      209) check_req O11 227 209 'detect_pr_on_set_log' ;;
      210) check_req O12 224 210 'exercise_storage_refs_ok / exercise_media_origin' ;;
      216) check_req O13 237 216 'penalize_points' ;;
    esac
  fi
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$BASE" >/dev/null 2>&1 || { ok=0; bad=$(basename "$f"); break; }; done
row "O05 the chain applies in order through $THROUGH (positive control)" $ok "${bad:-all applied}"

# O06-O09 each predecessor refuses once its successor's body is live, and the successor's rule stands
check_pred(){ # id pred succ fn marker
  fresh_copy; local r n
  r=$(try_apply "$COPY" "$2")
  n=$(q "$COPY" "select count(*) from pg_proc where proname='$4' and prosrc like '%$5%'")
  row "$1 $2 refuses to apply after $3 ($3's rule on $4() stands)" $([[ $r == *"must not be applied after migration $3"* && $n == 1 ]] && echo 1 || echo 0) "$r; $3_body_live=$n"
}
check_pred O06 194 218 accept_coach_invite 'NOT public.is_coach_profile(v_inv.coach_id)'
check_pred O07 205 214 enforce_registration_integrity '214 (R2-F1)'
check_pred O08 206 211 coaching_calls_parties '211 (R3-D2'
check_pred O09 207 215 workout_sessions_server_lifecycle '215: a session always has a status'
# O14-O16 (integration review IR-6): the Phase 5 supersessions of pending functions
if [[ "$THROUGH" > 236 ]]; then
  check_pred O14 209 227 detect_pr_on_set_log 'library_exercise_id'
  check_pred O15 210 224 exercise_storage_refs_ok 'exercise-media/published/'
  check_pred O16 216 237 penalize_points 'score_rules'
fi

# O10 positive: re-running a successor on a database that already has it is a no-op that applies
"${PSQL[@]}" -c "drop database if exists $COPY" postgres >/dev/null 2>&1
out=""; ok=1; for v in 211 214 215 218; do r=$(try_apply "$BASE" $v); out+="$v:$r "; [[ $r == ok ]] || ok=0; done
row "O10 each successor re-applies cleanly once its predecessor is in place (positive control)" $ok "$out"

res="${res%$'\n'}"
printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-10} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
