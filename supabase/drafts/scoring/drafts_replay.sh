#!/usr/bin/env bash
# Scoring DRAFTS harness (PROV-SCORING-A v4, B, F05 A/B/C, workout-logs S-07 B). LOCAL EVIDENCE ONLY.
# Each draft is applied to a throwaway copy of $QAX_DB, which must be a loopback replay built through 225
# (supabase/tests/local/scoring_integrity_220_225_replay.sh --build 225). Nothing here is a migration.
#   QAX_DB=<db through 225> drafts_replay.sh       exit 0 all PASS, 1 a FAIL, 2 credential set, 3 no server, 5 psql
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:?set QAX_DB to a replay built through 225}"; C="${DB}_draft_$$"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER" >&2; exit 3; }
[[ "$("${PSQL[@]}" -c "select to_regclass('public.score_rules') is not null and exists (select 1 from information_schema.columns where table_name='workout_logs' and column_name='session_id')" "$DB")" == t ]] || { echo "BASE|$DB is not built through 225" >&2; exit 3; }
trap '"${PSQL[@]}" -c "drop database if exists $C" postgres >/dev/null 2>&1' EXIT
all=""
run(){ # label, sql file, psql vars..., -- drafts...
  local label=$1 file=$2; shift 2; local vars=(); while [[ $# -gt 0 && $1 != -- ]]; do vars+=("$1"); shift; done; shift
  "${PSQL[@]}" -c "drop database if exists $C" -c "create database $C template $DB" postgres >/dev/null || { echo "PSQL-ERROR|copy" >&2; exit 5; }
  for d in "$@"; do "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/$d" "$C" >/dev/null 2>&1 || { echo "PSQL-ERROR|$d did not apply" >&2; exit 5; }; done
  local out; out=$("${PSQL[@]}" ${vars[@]+"${vars[@]}"} -f "$HERE/$file" "$C" 2>&1)
  grep -q '^psql:.*ERROR' <<<"$out" && { grep -m3 ERROR <<<"$out" >&2; echo "PSQL-ERROR|$label" >&2; exit 5; }
  all+=$(grep -E '^(PASS|FAIL)\|' <<<"$out" | awk -v l="$label" 'BEGIN{FS=OFS="|"} {$2="[" l "] " $2; print}')$'\n'
}
run "A v4"        a4_replay.sql            -- PROV_SCORING_A_v4_award_action.sql
run "A v4 + B"    b_replay.sql             -- PROV_SCORING_A_v4_award_action.sql PROV_SCORING_B_revoke_client_awards.sql
run "S-07 A (225)" s07b_replay.sql -v variant=A --
run "S-07 B"      s07b_replay.sql -v variant=B -- PROV_WORKOUT_LOGS_SESSIONLESS_B_refuse.sql
run "F05 none"    f05_replay.sql  -v variant=none --
run "F05 A"       f05_replay.sql  -v variant=A -- PROV_F05_A_coach_or_admin.sql
run "F05 B"       f05_replay.sql  -v variant=B -- PROV_F05_B_admin_only.sql
run "F05 C"       f05_replay.sql  -v variant=C -- PROV_F05_C_server_only.sql
printf '%s' "$all"
n=$(printf '%s' "$all" | grep -c . || true); f=$(printf '%s' "$all" | grep -c '^FAIL|' || true)
echo "DRAFTS $n rows, $f FAIL ([F05 none] PASS rows record that today any member creates a challenge: the reproduction)"
(( n >= ${MIN_RESULTS:-56} )) || { echo "TOO-FEW|$n" >&2; exit 6; }
(( f == 0 ))
