#!/usr/bin/env bash
# Runs hardening_220_223_replay.sql against a LOOPBACK scratch replay, then the 222 last-seat race
# on a throwaway copy. LOCAL EVIDENCE ONLY. Refuses any non-loopback target and any QA/production
# credential. (Phase 5 hardening: reviews R1-1, R1-8, R3-1, R3-10, R3-17.)
#
#   hardening_220_223_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   hardening_220_223_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                            (NNN=219 is the pre-fix candidate -- the refusal rows FAIL,
#                                            which is the reproduction -- and NNN=223 the post-fix one)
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

out=$("${PSQL[@]}" -f "$HERE/hardening_220_223_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside run_as() failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# RACE-222: two members take the LAST seat at once (the app's _register sent from two phones). The
# event row lock serialises them: one registration, one 'event is full', counter 1. Committed
# fixtures, so on a throwaway copy of $DB, dropped after.
R="${DB}_race_$$"; RT=$(mktemp -d)
U1=f2200000-0000-0000-0000-0000000000d1; U2=f2200000-0000-0000-0000-0000000000d2; EV=f2200000-0000-0000-0000-00000000ee09
"${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1 || { echo "PSQL-ERROR|race copy" >&2; exit 5; }
"${PSQL[@]}" "$R" >/dev/null 2>&1 <<SQL
insert into auth.users(id,email) values ('$U1','hd-race1@local'),('$U2','hd-race2@local');
insert into auth.users(id,email) values ('f2200000-0000-0000-0000-0000000000d9','hd-race-host@local');
insert into public.events(id,title,event_date,vendor_id,status,is_free,price,max_capacity)
values ('$EV','Last seat',now()+interval '9 days','f2200000-0000-0000-0000-0000000000d9','published',true,0,1);
SQL
take(){ "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"sub":"$1","role":"authenticated"}',true);
set local role authenticated;
insert into public.event_registrations(event_id,user_id,qr_code,status) values ('$EV','$1','TKT-RACE-$2','confirmed') returning 'R:ok';
select pg_sleep($3);
commit;
SQL
}
take $U1 a 2 > "$RT/a" & sleep 0.5; take $U2 b 0 > "$RT/b"; wait
oks=$(cat "$RT/a" "$RT/b" | grep -c 'R:ok' || true); full=$(cat "$RT/a" "$RT/b" | grep -c 'event is full' || true)
fin=$("${PSQL[@]}" "$R" -c "select (select count(*) from public.event_registrations where event_id='$EV')||'/'||coalesce((select current_registered from public.events where id='$EV')::text,'null')" 2>/dev/null)
[[ "$oks" == 1 && "$full" == 1 && "$fin" == "1/1" ]] && ok=PASS || ok=FAIL
res+=$'\n'"$ok|RACE-222 two members taking the last seat at once: one registration, one 'event is full', counter 1 (R3-10)|ok=$oks full=$full rows/counter=$fin"
rm -rf "$RT"
"${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1

printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-29} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
