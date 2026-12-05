#!/usr/bin/env bash
# Runs relationship_transitions_203_replay.sql against a LOOPBACK scratch replay, then a two-session
# race (client ends while the coach writes) in four orders on a throwaway copy. LOCAL EVIDENCE ONLY.
# Refuses any non-loopback target and any QA/production credential.
#
#   relationship_transitions_203_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   relationship_transitions_203_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                            (NNN=202 gives the pre-fix replay, NNN=203 the post-fix one)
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

out=$("${PSQL[@]}" -f "$HERE/relationship_transitions_203_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside run_as() failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# The race: the client ends the relationship while the coach writes 'active' (no status filter,
# as an attacker would), in both orders, from 'pending' and from 'active', and in both write shapes
# the API allows: a plain UPDATE and PostgREST's upsert (review F, F7). The client's committed
# end must stand. Committed fixtures, so on a throwaway copy of $DB, dropped after.
K=2b300000-0000-0000-0000-0000000000e1; C=2b300000-0000-0000-0000-0000000000e2
for shape in update upsert; do for start in pending active; do for order in client_first coach_first; do
  R="${DB}_race_$$"
  "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1 || { echo "PSQL-ERROR|race copy" >&2; exit 5; }
  "${PSQL[@]}" "$R" >/dev/null <<SQL
insert into auth.users(id,email) values ('$K','r203-race-coach@local'),('$C','r203-race-client@local');
update public.user_profiles set role='coach' where id='$K';
do \$elig\$ begin if to_regclass('public.coach_eligibility') is not null then execute \$q\$insert into public.coach_eligibility(coach_id, status) select id, 'approved' from public.user_profiles where role = 'coach' on conflict (coach_id) do update set status = 'approved'\$q\$; end if; end \$elig\$;
insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values ('$C','$K','$start','client');
SQL
  as(){ "${PSQL[@]}" "$R" >/dev/null 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"sub":"$1","role":"authenticated"}',true);
set local role authenticated;
$2;
select pg_sleep($3);
commit;
SQL
  }
  END_SQL="update public.coach_client_relationships set status='cancelled' where client_id='$C' and coach_id='$K'"
  if [[ $shape == update ]]; then
    COACH_SQL="update public.coach_client_relationships set status='active' where client_id='$C' and coach_id='$K'"
  else
    COACH_SQL="insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values ('$C','$K','pending','coach') on conflict (client_id,coach_id) do update set status='active'"
    # (proposed row 'pending', as in R10: insert RLS refuses a coach's proposed 'active' row before
    # the conflict is considered, which made an 'active' proposal a vacuous race)
  fi
  if [[ $order == client_first ]]; then as "$C" "$END_SQL" 2 & sleep 0.5; as "$K" "$COACH_SQL" 0; wait
  else as "$K" "$COACH_SQL" 2 & sleep 0.5; as "$C" "$END_SQL" 0; wait; fi
  fin=$("${PSQL[@]}" "$R" -c "select status from public.coach_client_relationships where client_id='$C' and coach_id='$K'")
  [[ "$fin" == cancelled ]] && ok=PASS || ok=FAIL
  if [[ $order == coach_first ]]; then label="(positive control: the client ends after the coach)"; else label="the client's committed end stands against a waiting coach write"; fi
  res+=$'\n'"$ok|RACE-$shape-$start-$order $label|final=$fin"
  "${PSQL[@]}" -c "drop database $R" postgres >/dev/null 2>&1
done; done; done

printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-36} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
