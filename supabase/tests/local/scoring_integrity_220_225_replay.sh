#!/usr/bin/env bash
# Runs scoring_integrity_220_225_replay.sql (+ three concurrency rows) against a LOOPBACK scratch replay.
# LOCAL EVIDENCE ONLY. Refuses any non-loopback target and any QA/production credential.
#
#   scoring_integrity_220_225_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   scoring_integrity_220_225_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                            (NNN=219 is the pre-fix replay -- the refusal rows FAIL, which
#                                            is the reproduction -- and NNN=225 the post-fix one)
#
#   exit 0 every assertion PASSed   1 an assertion FAILed   2 a credential is set
#   3 no server   5 psql failed   6 too few results   7 build failed
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:-lr}"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER|127.0.0.1 unreachable" >&2; exit 3; }

if [[ "${1:-}" == "--build" ]]; then
  through="${2:?--build needs a migration version, e.g. 225}"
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
    "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$DB" >/dev/null 2>&1 || { echo "BUILD|$(basename "$f") did not replay" >&2; exit 7; }
  done
  echo "BUILT|$DB = shim + platform default privileges + migrations 000-$through"
fi

out=$("${PSQL[@]}" -f "$HERE/scoring_integrity_220_225_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside run_as() failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# Concurrency (222). Committed fixtures, so on a throwaway copy of $DB, dropped after. Each caller holds its
# transaction open for a moment so the calls overlap; every caller must return points or 0 -- never an
# unexpected error -- and the member is paid exactly once per key / per meal / per opened session.
U=a2200000-0000-0000-0000-00000000f0f1; SID=a2200000-0000-0000-0000-00000000f0f2
R="${DB}_race_$$"; RT=$(mktemp -d)
cleanup(){ rm -rf "$RT"; "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1 || true; }
trap cleanup EXIT
"${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1 || { echo "PSQL-ERROR|race copy" >&2; exit 5; }
"${PSQL[@]}" "$R" >/dev/null <<SQL
insert into auth.users(id,email) values ('$U','si-race@local');
insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,started_at) values ('$SID','$U','wk-race','Race','in_progress',now()-interval '1 minute');
insert into public.nutrition_logs(user_id,food_name,calories) values ('$U','A',1),('$U','B',2);
SQL
call(){ "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"sub":"$U","role":"authenticated"}',true);
set local role authenticated;
select 'R:'||public.award_points($1);
select pg_sleep($2);
commit;
SQL
}
day(){ "${PSQL[@]}" "$R" -c "select to_char((now() at time zone 'UTC')::date + ($1), 'YYYY-MM-DD')"; }
D0=$(day 0); DM=$(day -1); DP=$(day 1)
state(){ "${PSQL[@]}" "$R" -c "select count(*) filter (where action='$1')||'/'||coalesce((select lifetime_score from public.user_scores where user_id='$U'),0) from public.score_events where user_id='$U'"; }

# K1 six identical once-a-day awards at once
for i in 1 2 3 4 5 6; do call "'nutrition','protein_goal',15,null,null,'protein:$D0'" 1 > "$RT/k1_$i" & done; wait
errs=$(cat "$RT"/k1_* | grep -c ERROR || true); paid=$(cat "$RT"/k1_* | grep -c 'R:15' || true); st=$(state protein_goal)
[[ "$errs" == 0 && "$paid" == 1 && "$st" == "1/15" ]] && ok=PASS || ok=FAIL
res+=$'\n'"$ok|K1 six concurrent identical awards: one event, paid once, no caller errors|events/lifetime=$st paid_calls=$paid errors=$errs"

# K2 one opened session, three concurrent start awards under the three device-day keys
for d in "$DM" "$D0" "$DP"; do call "'workouts','workout_start',5,'workout','wk-race','workout_start:wk-race:$d'" 1 > "$RT/k2_$d" & done; wait
odd=$(cat "$RT"/k2_* | grep ERROR | grep -v 'not the caller' | grep -vc 'transaction is aborted' || true); st=$(state workout_start)
[[ "$odd" == 0 && "${st%%/*}" == 1 ]] && ok=PASS || ok=FAIL
res+=$'\n'"$ok|K2 one opened session cannot be paid three times by racing three day keys|workout_start events/lifetime=$st unexpected_errors=$odd"

# K3 two unpaid meals, four concurrent legacy (timestamp) meal awards
for i in 1 2 3 4; do call "'nutrition','meal_log',5,'meal','17647900000000$i','meal:17647900000000$i'" 1 > "$RT/k3_$i" & done; wait
odd=$(cat "$RT"/k3_* | grep ERROR | grep -v 'not the caller' | grep -vc 'transaction is aborted' || true); st=$(state meal_log)
[[ "$odd" == 0 && "${st%%/*}" == 2 ]] && ok=PASS || ok=FAIL
res+=$'\n'"$ok|K3 two meals, four racing legacy meal awards: exactly two paid|meal_log events/lifetime=$st unexpected_errors=$odd"

printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-80} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
