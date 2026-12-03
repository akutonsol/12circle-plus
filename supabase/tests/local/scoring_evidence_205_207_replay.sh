#!/usr/bin/env bash
# Runs scoring_evidence_205_207_replay.sql against a LOOPBACK scratch replay. LOCAL EVIDENCE ONLY.
# Refuses any non-loopback target and any QA/production credential.
#
#   scoring_evidence_205_207_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   scoring_evidence_205_207_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                            (NNN=204 gives the pre-fix replay -- the refusal rows FAIL,
#                                            which is the reproduction of F06, F07 and E3 -- and NNN=207
#                                            the post-fix one)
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
  through="${2:?--build needs a migration version, e.g. 202}"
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

out=$("${PSQL[@]}" -f "$HERE/scoring_evidence_205_207_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside run_as() failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# The race (207): the app's completeSession sent twice at once for one session (a retry over a slow
# network, or two devices). One completion: completed_at is the first commit's, one notification, and
# neither caller errors. Committed fixtures, so on a throwaway copy of $DB, dropped after.
U=e5c00000-0000-0000-0000-0000000000f1; SID=e5c00000-0000-0000-0000-00000000f5f1
R="${DB}_race_$$"; RT=$(mktemp -d)
"${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1 || { echo "PSQL-ERROR|race copy" >&2; exit 5; }
"${PSQL[@]}" "$R" >/dev/null <<SQL
insert into auth.users(id,email) values ('$U','se-race@local');
insert into public.workout_sessions(id,user_id,workout_id,workout_title,status,started_at) values ('$SID','$U','wk-race','Race','in_progress',now()-interval '20 minutes');
SQL
complete(){ "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"sub":"$U","role":"authenticated"}',true);
set local role authenticated;
update public.workout_sessions set status='completed', completed_at=now()-interval '$2 days', duration_seconds=$3 where id='$SID' returning 'R:'||to_char(completed_at,'HH24:MI:SS.US')||':'||duration_seconds;
select pg_sleep($1);
commit;
SQL
}
complete 2 1 600 > "$RT/a" & sleep 0.5; complete 0 5 900 > "$RT/b"; wait
a=$(grep -o 'R:[0-9:.]*' "$RT/a" | head -1); b=$(grep -o 'R:[0-9:.]*' "$RT/b" | head -1)
errs=$(cat "$RT/a" "$RT/b" | grep -c ERROR || true)
fin=$("${PSQL[@]}" "$R" -c "select to_char(completed_at,'HH24:MI:SS.US')||':'||duration_seconds||'|'||(select count(*) from public.notifications where recipient_id='$U' and data->>'session_id'='$SID') from public.workout_sessions where id='$SID'")
[[ "$errs" == 0 && "R:${fin%%|*}" == "$a" && "$b" == "$a" && "${fin##*|}" == 1 ]] && ok=PASS || ok=FAIL
res+=$'\n'"$ok|RACE-207 two concurrent completions of one session: one completion (the first commit's time and duration), one notice, no error|first=$a second=$b final=$fin errors=$errs"
rm -rf "$RT"
"${PSQL[@]}" -c "drop database $R" postgres >/dev/null 2>&1
printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-44} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
