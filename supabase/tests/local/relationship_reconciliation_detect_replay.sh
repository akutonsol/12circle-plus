#!/usr/bin/env bash
# Exercises supabase/scripts/relationship_reconciliation_detect_readonly.sql on a LOOPBACK throwaway copy.
# LOCAL EVIDENCE ONLY. Refuses any non-loopback target and any QA/production credential.
#
#   relationship_reconciliation_detect_replay.sh              run against $QAX_DB (default lr), copied first
#   relationship_reconciliation_detect_replay.sh --build NNN  (re)build $QAX_DB from shim + 000-NNN first
#                                                             (--build qa = QA's declared state: 000-192
#                                                             without 182-186, from expected_applied.json)
# The fixtures are written into "<QAX_DB>_recon" (a copy, dropped at the end) and committed, because the
# detector runs only in a READ ONLY transaction. Asserts: it refuses read-write and JWT callers; it
# writes nothing; each planted class is found exactly for its pair; clean pairs produce no finding.
#   exit 0 all PASS   1 a FAIL   2 credential set   3 no server   5 psql failed   6 too few   7 build failed
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:-lr}"; CP="${DB}_recon"
DET="${DETECTOR:-$REPO/supabase/scripts/relationship_reconciliation_detect_readonly.sql}"   # DETECTOR: mutation testing only
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER|127.0.0.1 unreachable" >&2; exit 3; }

if [[ "${1:-}" == "--build" ]]; then
  through="${2:?--build needs a migration version or 'qa'}"
  excl=""
  if [[ "$through" == "qa" ]]; then
    through=$(python3 -c "import json;print(json.load(open('$REPO/supabase/expected_applied.json'))['environments']['qa']['applied_through'])")
    excl=$(python3 -c "import json;print(' '.join(json.load(open('$REPO/supabase/expected_applied.json'))['environments']['qa']['excluded']))")
  fi
  "${PSQL[@]}" -c "drop database if exists $DB" -c "create database $DB" postgres >/dev/null
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/shim.sql" "$DB" >/dev/null 2>&1 || { echo "BUILD|shim.sql failed" >&2; exit 7; }
  "${PSQL[@]}" -v ON_ERROR_STOP=1 "$DB" >/dev/null <<'SQL' || { echo "BUILD|default privileges failed" >&2; exit 7; }
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
SQL
  for f in "$REPO"/supabase/migrations/*.sql; do
    v="$(basename "$f")"; v="${v%%_*}"
    [[ "$v" > "$through" ]] && continue
    [[ " $excl " == *" $v "* ]] && continue
    "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$DB" >/dev/null 2>&1 || { echo "BUILD|$(basename "$f") did not replay" >&2; exit 7; }
  done
  echo "BUILT|$DB = shim + platform default privileges + migrations 000-$through${excl:+ minus $excl}"
fi

"${PSQL[@]}" -c "drop database if exists $CP" -c "create database $CP template $DB" postgres >/dev/null
trap '"${PSQL[@]}" -c "drop database if exists $CP" postgres >/dev/null 2>&1 || true' EXIT
"${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/relationship_reconciliation_detect_fixtures.sql" "$CP" >/dev/null 2>&1 \
  || { "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/relationship_reconciliation_detect_fixtures.sql" "$CP" 2>&1 | grep ERROR | head -3 >&2; echo "FIXTURES|failed" >&2; exit 5; }

res=()
ok(){ res+=("PASS|$1|$2"); }; ko(){ res+=("FAIL|$1|$2"); }
# G1 refuses a read-write transaction
o=$("${PSQL[@]}" -f "$DET" "$CP" 2>&1 || true)
grep -q 'READ ONLY transaction' <<<"$o" && ! grep -q '^FACTS' <<<"$o" && ok G1 "read-write refused" || ko G1 "read-write not refused: $(head -c 120 <<<"$o")"
# G2 refuses a JWT-carrying session
o=$(PGOPTIONS='-c default_transaction_read_only=on -c request.jwt.claims={"sub":"x"}' "${PSQL[@]}" -f "$DET" "$CP" 2>&1 || true)
grep -q 'end-user JWT' <<<"$o" && ok G2 "JWT session refused" || ko G2 "JWT session not refused: $(head -c 120 <<<"$o")"
# run it read-only; it must write nothing (xact counters and the row count of every table unchanged)
before=$("${PSQL[@]}" -c "select sum(n_tup_ins+n_tup_upd+n_tup_del) from pg_stat_user_tables" "$CP")
out=$(PGOPTIONS='-c default_transaction_read_only=on' "${PSQL[@]}" -F '|' -v ON_ERROR_STOP=1 -f "$DET" "$CP" 2>&1) \
  || { echo "$out" | head -3 >&2; echo "PSQL-ERROR|detector failed read-only" >&2; exit 5; }
sleep 1
after=$("${PSQL[@]}" -c "select sum(n_tup_ins+n_tup_upd+n_tup_del) from pg_stat_user_tables" "$CP")
[[ "$before" == "$after" ]] && ok G3 "no tuple written ($before)" || ko G3 "tuples changed $before -> $after"
grep -q '^FACTS|info||||-|.*"role_bypasses_rls": true' <<<"$out" && ok G4 "facts row present, superuser" || ko G4 "facts row missing: $(grep '^FACTS' <<<"$out" | head -c 200)"
[[ -n "${SHOW:-}" ]] && printf '%s\n' "$out"

fx=$("${PSQL[@]}" -F '|' -c "select tag, k, c from public._recon_fx" "$CP")
kid(){ awk -F'|' -v t="$1" '$1==t{print $2}' <<<"$fx"; }
cid(){ awk -F'|' -v t="$1" '$1==t{print $3}' <<<"$fx"; }
expect(){ # class tag(client) [coach-tag]
  local cl=$1 c=$(cid "$2") n
  n=$(awk -F'|' -v cl="$cl" -v c="$c" '$1==cl && $4==c' <<<"$out" | grep -c . || true)
  (( n == 1 )) && ok "C-$cl" "found for $2" || ko "C-$cl" "expected 1 row for $2, got $n"
}
expect TWO_LIVE_COACH_SCOPED TWO_LIVE
expect ENDED_WITH_LIVE_SUB ENDED_LIVE
expect SUSPENDED_WITH_LIVE_SUB SUSP_LIVE
expect LIVE_SUB_NO_RELATIONSHIP NO_REL
expect ACTIVE_SUB_ENDED SUB_ENDED
if grep -q '"has_193_activated_by": true' <<<"$out"; then expect ACTIVE_PAID_NO_MONEY PAID_NO_MONEY
else n=$(grep -c '^ACTIVE_PAID_NO_MONEY|' <<<"$out" || true); (( n == 0 )) && ok C-ACTIVE_PAID_NO_MONEY "n/a without 193 (no activated_by): 0 rows" || ko C-ACTIVE_PAID_NO_MONEY "$n rows without 193"; fi
expect ACTIVE_WITH_END_RECORD END_RECORD
expect CANCELLED_NO_END_TIME NO_END_TIME
expect COACH_NOT_A_COACH NOT_COACH
expect UNKNOWN_STATUS UNKNOWN
expect INVITE_ROW_NOT_ACTIVE INVITE
expect CLIENT_MULTI_ACTIVE MULTI
expect CREDITS_NO_RELATIONSHIP CREDITS
n=$(grep -c '^SELF_RELATIONSHIP|' <<<"$out" || true); (( n == 1 )) && ok C-SELF_RELATIONSHIP "found" || ko C-SELF_RELATIONSHIP "got $n"
# clean pairs: no finding at all (ACTIVE_PAID_NO_MONEY only applies with 193's activated_by)
for t in OK_PAID OK_ENDED OK_PKG_AFTER OK_SINGLE_SUB; do
  c=$(cid "$t"); n=$(awk -F'|' -v c="$c" '$4==c' <<<"$out" | grep -c . || true)
  (( n == 0 )) && ok "N-$t" "no finding" || ko "N-$t" "$n finding(s): $(awk -F'|' -v c="$c" '$4==c{print $1}' <<<"$out" | tr '\n' ' ')"
done
# no finding names a client outside the fixtures (the self-relationship account is planted separately)
self=$("${PSQL[@]}" -c "select md5('recon-self')::uuid" "$CP")
stray=$(awk -F'|' '$1!="FACTS" && $4!=""{print $4}' <<<"$out" | sort -u | while read -r c; do
  grep -q "$c" <<<"$fx" || [[ "$c" == "$self" ]] || echo "$c"; done | grep -c . || true)
(( stray == 0 )) && ok N-STRAY "every finding is a planted pair" || ko N-STRAY "$stray finding(s) outside the fixtures"
printf '%s\n' "${res[@]}"
n=${#res[@]}
(( n >= ${MIN_RESULTS:-23} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "${res[@]}" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
