#!/usr/bin/env bash
# Required-functions guard. LOCAL EVIDENCE ONLY (loopback scratch replay).
# Refuses any non-loopback target and any QA/production credential.
#
# Every RPC the app (apps/mobile/lib) or an Edge Function (supabase/functions) calls by
# name must exist in `public` after the migrations replay, and every RPC the app calls
# must be executable by `authenticated`. The names are read from the source at run time,
# so a new call site is covered without editing this file.
#
# And each such RPC has exactly ONE signature in `public`: PostgREST calls by name with named
# arguments, so a second overload (e.g. an old (text) left beside a new (text, uuid DEFAULT NULL))
# makes every call ambiguous -- PGRST203, the feature stops working. Found 2026-12-02: applying
# the expected-account tranche before the 194 invite fix leaves accept_coach_invite with two.
#
# LIMIT (independent review 2026-12-02): names, overload count and EXECUTE only. A DROP+CREATE that
# renames or retypes a parameter still passes here and fails in the app (PGRST202);
# argument names are checked by each function's own harness, not by this guard.
# Like every harness here, --build rebuilds $QAX_DB (default lr, the scratch replay).
#
# Why: a migration that DROPs a function and fails to recreate it (or recreates it
# without its grant) replays cleanly and passes every behavioural harness that does not
# happen to call it — the app then fails at run time (PGRST202 / 42501). Found
# 2026-12-02: a design draft dropped generate_client_plan() and accept_coach_invite(text)
# with their replacements left as commented placeholders (DRAFT-RPC-01).
#
#   required_functions_replay.sh              check the existing replay ($QAX_DB, default lr)
#   required_functions_replay.sh --build NNN  first (re)build it from shim.sql + migrations 000-NNN
#
#   exit 0 all present   1 a function is missing or not executable   2 a credential is set
#   3 no server   5 psql failed   6 no call sites found   7 build failed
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

# `.rpc('name'` and `.rpc(\n  'name'` (Dart), `.rpc('name'` / `.rpc("name"` (TypeScript).
names_in() { grep -rhzoE "\.rpc\([[:space:]]*['\"][a-z_0-9]+['\"]" "$@" 2>/dev/null \
  | tr '\n\0' '  ' | grep -oE "rpc\( *['\"][a-z_0-9]+" | sed -E "s/.*['\"]//" | sort -u || true; }
app=$(names_in "$REPO/apps/mobile/lib")
fns=$(names_in "$REPO/supabase/functions")
[[ -n "$app" ]] || { echo "NO-CALL-SITES|no .rpc() call found in apps/mobile/lib" >&2; exit 6; }

check() {  # $1 name  $2 app|function
  "${PSQL[@]}" "$DB" -v n="$1" -v who="$2" <<'SQL'
select case
  when not exists (select 1 from pg_proc p join pg_namespace s on s.oid=p.pronamespace
                    where s.nspname='public' and p.proname=:'n')
    then 'FAIL|' || :'who' || ' rpc ' || :'n' || '|missing from public'
  when (select count(*) from pg_proc p join pg_namespace s on s.oid=p.pronamespace
         where s.nspname='public' and p.proname=:'n') > 1
    then 'FAIL|' || :'who' || ' rpc ' || :'n' || '|' || (select count(*) from pg_proc p join pg_namespace s on s.oid=p.pronamespace
         where s.nspname='public' and p.proname=:'n') || ' overloads: a call by name is ambiguous (PGRST203)'
  when :'who' = 'app' and not exists (select 1 from pg_proc p join pg_namespace s on s.oid=p.pronamespace
                    where s.nspname='public' and p.proname=:'n'
                      and has_function_privilege('authenticated', p.oid, 'EXECUTE'))
    then 'FAIL|app rpc ' || :'n' || '|present but authenticated cannot EXECUTE any overload'
  else 'PASS|' || :'who' || ' rpc ' || :'n' || '|present' end;
SQL
}
res=""
for n in $app; do res+="$(check "$n" app)"$'\n'; done
for n in $fns; do res+="$(check "$n" function)"$'\n'; done
res=$(printf '%s' "$res" | grep -E '^(PASS|FAIL)\|' || true)
printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-50} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
