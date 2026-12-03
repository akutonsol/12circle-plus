#!/usr/bin/env bash
# Runs webhook_activation_204_replay.sql against a LOOPBACK scratch replay, then two-session races
# between the Stripe webhook's activation and a client's (or billing's) end, and between two
# deliveries of the same event, on throwaway copies. LOCAL EVIDENCE ONLY.
# Refuses any non-loopback target and any QA/production credential.
#
#   webhook_activation_204_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   webhook_activation_204_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                            (NNN=203 gives the pre-fix replay, NNN=204 the post-fix one)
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

out=$("${PSQL[@]}" -f "$HERE/webhook_activation_204_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside the helpers failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# Races need committed fixtures, so each runs on a throwaway copy of $DB, dropped after.
K=2c400000-0000-0000-0000-0000000000e1; C=2c400000-0000-0000-0000-0000000000e2
has_fn=$("${PSQL[@]}" "$DB" -c "select count(*) from pg_proc where proname='activate_paid_relationship'")
copy(){ # $1 starting status, or none
  R="${DB}_race_$$"
  "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1 || { echo "PSQL-ERROR|race copy" >&2; exit 5; }
  "${PSQL[@]}" "$R" >/dev/null <<SQL
insert into auth.users(id,email) values ('$K','w204-race-coach@local'),('$C','w204-race-client@local');
update public.user_profiles set role='coach' where id='$K';
do \$elig\$ begin if to_regclass('public.coach_eligibility') is not null then execute \$q\$insert into public.coach_eligibility(coach_id, status) select id, 'approved' from public.user_profiles where role = 'coach' on conflict (coach_id) do update set status = 'approved'\$q\$; end if; end \$elig\$;
SQL
  [[ $1 != none ]] && "${PSQL[@]}" "$R" >/dev/null -c "insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by) values ('$C','$K','$1','client')"
  return 0
}
drop(){ "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1; }
row(){ "${PSQL[@]}" "$R" -c "select status||' by='||coalesce(cancelled_by,'null')||' reason='||coalesce(cancel_reason,'null') from public.coach_client_relationships where client_id='$C' and coach_id='$K'"; }
client_end(){ "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"sub":"$C","role":"authenticated"}',true);
set local role authenticated;
update public.coach_client_relationships set status='cancelled', cancel_reason='privacy' where client_id='$C' and coach_id='$K' and status='active';
select pg_sleep($1);
commit;
SQL
}
billing_end(){ "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
set local role service_role;
update public.coach_client_relationships set status='cancelled', cancelled_by='billing', cancel_reason='subscription_ended', cancelled_at=now() where client_id='$C' and coach_id='$K' and status='active';
select pg_sleep($1);
commit;
SQL
}
activate(){ # $1 purchase-time SQL  $2 sleep
  "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
set local role service_role;
select 'rpc:'||public.activate_paid_relationship('$C','$K', $1);
select pg_sleep($2);
commit;
SQL
}

# EVIDENCE (not a test): the old two-request shape -- read, a client end commits, unconditional upsert.
copy active
"${PSQL[@]}" "$R" >/dev/null -c "set role service_role; select status from public.coach_client_relationships where client_id='$C' and coach_id='$K'"
client_end 0 >/dev/null
"${PSQL[@]}" "$R" >/dev/null -c "set role service_role; insert into public.coach_client_relationships(client_id,coach_id,status) values ('$C','$K','active') on conflict (client_id,coach_id) do update set status=excluded.status"
evidence="EVIDENCE|the pre-204 read-then-upsert after a client end in between|final=$(row)"
drop

if [[ $has_fn == 0 ]]; then
  for id in W0 W0b W1 W2 W3 W4 W5 W6; do res+=$'\n'"FAIL|$id|activate_paid_relationship does not exist (pre-204)"; done
else
  # W1 the client's end holds the row; a purchase from before it arrives meanwhile -> the end stands
  copy active; out=$( (client_end 2 & sleep 0.5; activate "now() - interval '1 hour'" 0; wait) 2>&1 ); f=$(row)
  [[ $f == "cancelled by=client reason=privacy" && $out == *"rpc:left:"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W1 a purchase racing the client's end waits, sees it and leaves it; the end record survives|final=$f $(grep -o 'rpc:.*' <<<"$out")"; drop
  # W2 (positive control) the activation commits first, then the client ends -> ended
  copy active; out=$( (activate "now()" 2 & sleep 0.5; client_end 0; wait) 2>&1 ); f=$(row)
  [[ $f == "cancelled by=client reason=privacy" && $out == *rpc:activated* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W2 (positive control) activation first, then the client's end: ended|final=$f $(grep -o 'rpc:.*' <<<"$out")"; drop
  # W3 two deliveries of the same event at once, no row yet -> exactly one active row, both succeed
  copy none; out=$( (activate "now() - interval '1 hour'" 2 & sleep 0.5; activate "now() - interval '1 hour'" 0; wait) 2>&1 )
  n=$("${PSQL[@]}" "$R" -c "select count(*)||':'||string_agg(status,',') from public.coach_client_relationships where client_id='$C' and coach_id='$K'")
  [[ $n == "1:active" && $(grep -c 'rpc:activated' <<<"$out") == 2 ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W3 concurrent duplicate deliveries on a new pair: one active row, both answered|rows=$n"; drop
  # W4 the billing end holds the row; a late checkout from before it arrives meanwhile -> the end stands
  copy active; out=$( (billing_end 2 & sleep 0.5; activate "now() - interval '1 hour'" 0; wait) 2>&1 ); f=$(row)
  [[ $f == "cancelled by=billing reason=subscription_ended" && $out == *"rpc:left:"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W4 a late checkout racing the billing end leaves it|final=$f"; drop
  # W5 a client restoring (decision 1) while a purchase from before its old end arrives: the restore stands
  copy active; client_end 0 >/dev/null
  restore_sql="update public.coach_client_relationships set status='active' where client_id='$C' and coach_id='$K'"
  out=$( ( "${PSQL[@]}" "$R" 2>&1 <<SQL & sleep 0.5; activate "now() - interval '1 hour'" 0; wait
begin;
select set_config('request.jwt.claims','{"sub":"$C","role":"authenticated"}',true);
set local role authenticated;
$restore_sql;
select pg_sleep(2);
commit;
SQL
) 2>&1 ); f=$(row)
  [[ $f == "active by=null reason=null" && $out == *rpc:activated* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W5 a client's own restore holds the row; an old purchase waits, then sees it active: activated, no stale end record|final=$f $(grep -o 'rpc:.*' <<<"$out")"; drop
  # W6 the other order: the old purchase is decided first ('left'), then the client restores -> active
  copy active; client_end 0 >/dev/null
  out=$( (activate "now() - interval '1 hour'" 2 & sleep 0.5; "${PSQL[@]}" "$R" >/dev/null 2>&1 <<SQL ; wait
begin;
select set_config('request.jwt.claims','{"sub":"$C","role":"authenticated"}',true);
set local role authenticated;
$restore_sql;
commit;
SQL
) 2>&1 ); f=$(row)
  [[ $f == "active by=null reason=null" && $out == *"rpc:left:"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W6 an old purchase decided first is left, then the client's own restore stands|final=$f $(grep -o 'rpc:.*' <<<"$out")"; drop
  # W0 review H P2-1: 204 refuses to apply where 203's trigger is missing (M204 overrides the file, for mutants)
  copy none
  "${PSQL[@]}" "$R" >/dev/null 2>&1 -c "drop function public.activate_paid_relationship(uuid,uuid,timestamptz)" -c "drop trigger trg_relationship_transitions on public.coach_client_relationships"
  err=$("${PSQL[@]}" -v ON_ERROR_STOP=1 -f "${M204:-$REPO/supabase/migrations/204_activate_paid_relationship_atomic.sql}" "$R" 2>&1) || true   # the refusal IS the expected outcome
  n=$("${PSQL[@]}" "$R" -c "select count(*) from pg_proc where proname='activate_paid_relationship'")
  [[ $err == *"requires migration 203"* && $n == 0 ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W0 migration 204 refuses to apply without 203's trigger, and creates nothing|fn=$n"; drop
  # W0b review A, A-3: a DISABLED 203 trigger is not 203 -- 204 refuses to apply there too
  copy none
  "${PSQL[@]}" "$R" >/dev/null 2>&1 -c "drop function public.activate_paid_relationship(uuid,uuid,timestamptz)" -c "alter table public.coach_client_relationships disable trigger trg_relationship_transitions"
  err=$("${PSQL[@]}" -v ON_ERROR_STOP=1 -f "${M204:-$REPO/supabase/migrations/204_activate_paid_relationship_atomic.sql}" "$R" 2>&1) || true
  n=$("${PSQL[@]}" "$R" -c "select count(*) from pg_proc where proname='activate_paid_relationship'")
  [[ $err == *"requires migration 203"* && $n == 0 ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W0b migration 204 refuses to apply while 203's trigger exists but is DISABLED|fn=$n"; drop
fi

printf '%s\n' "$evidence"
printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-30} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
