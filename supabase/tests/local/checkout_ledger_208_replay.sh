#!/usr/bin/env bash
# Runs checkout_ledger_208_replay.sql against a LOOPBACK scratch replay, then two-session races on
# the checkout ledger (two deliveries at once, a late 'unpaid' completion racing the async success,
# a failure racing a success) and on the session-credit grant, on throwaway copies.
# LOCAL EVIDENCE ONLY. Refuses any non-loopback target and any QA/production credential.
#
#   checkout_ledger_208_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   checkout_ledger_208_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                         (NNN=207 gives the pre-fix replay, NNN=208 the post-fix one)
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
  through="${2:?--build needs a migration version, e.g. 204}"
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

out=$("${PSQL[@]}" -f "$HERE/checkout_ledger_208_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside the helpers failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# Races need committed fixtures, so each runs on a throwaway copy of $DB, dropped after.
K=2c500000-0000-0000-0000-0000000000e1; C=2c500000-0000-0000-0000-0000000000e2; P=2c5000aa-0000-0000-0000-0000000000e3
has_ledger=$("${PSQL[@]}" "$DB" -c "select count(*) from pg_proc where proname='record_checkout_outcome'")
copy(){
  R="${DB}_race_$$"
  "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1 || { echo "PSQL-ERROR|race copy" >&2; exit 5; }
  "${PSQL[@]}" "$R" >/dev/null <<SQL
insert into auth.users(id,email) values ('$K','l205-race-coach@local'),('$C','l205-race-client@local');
update public.user_profiles set role='coach' where id='$K';
insert into public.payments(id,user_id,kind,coach_id,amount_cents,currency,status,sessions) values ('$P','$C','package','$K',12000,'usd','pending',5);
SQL
  return 0
}
drop(){ "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1; }
# one webhook delivery recording an outcome, holding its transaction open for $5 seconds
rec(){ # $1 state $2 event id $3 event type $4 payment_status $5 sleep
  "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
set local role service_role;
select 'rec:'||public.record_checkout_outcome('cs_race','$1','$2','$3','package','$C','$K','$P',12000,'usd','$4',null,null);
select pg_sleep($5);
commit;
SQL
}
grant_credits(){ # the webhook's credit upsert as PostgREST sends it; $1 sleep
  "${PSQL[@]}" "$R" 2>&1 <<SQL
begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
set local role service_role;
insert into public.client_session_credits(client_id,coach_id,payment_id,sessions_total) values ('$C','$K','$P',5)
  on conflict (payment_id) do nothing;
select 'grant:done';
select pg_sleep($1);
commit;
SQL
}
led(){ "${PSQL[@]}" "$R" -c "select count(*)||':'||string_agg(state||' review='||needs_review||' last='||last_event_id,',') from public.stripe_checkout_ledger where checkout_session_id='cs_race'"; }

# EVIDENCE (not a test): the pre-fix webhook granted credits for a package even when the checkout
# had no payment id (create-checkout continued after a failed pending-payment insert). Postgres treats
# NULLs as distinct, so the same event delivered twice grants the block twice.
copy
for i in 1 2; do "${PSQL[@]}" "$R" >/dev/null -c "insert into public.client_session_credits(client_id,coach_id,payment_id,sessions_total) values ('$C','$K',null,5) on conflict (payment_id) do nothing"; done
evidence="EVIDENCE|a package grant with no payment id, delivered twice (pre-fix webhook path)|blocks=$("${PSQL[@]}" "$R" -c "select count(*) from public.client_session_credits where client_id='$C' and payment_id is null")"
drop

if [[ $has_ledger == 0 ]]; then
  for id in R1 R2 R3 R4 R5 R6; do res+=$'\n'"FAIL|$id|record_checkout_outcome does not exist (pre-208)"; done
else
  # R1 two deliveries of the same paid completion at once: one row, one 'fulfilled', one 'unchanged'
  copy; out=$( (rec fulfilled evt_1 checkout.session.completed paid 2 & sleep 0.5; rec fulfilled evt_1 checkout.session.completed paid 0; wait) 2>&1 ); f=$(led)
  [[ $f == "1:fulfilled review=false last=evt_1" && $(grep -c 'rec:fulfilled' <<<"$out") == 1 && $(grep -c 'rec:unchanged: fulfilled' <<<"$out") == 1 ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|R1 concurrent duplicate deliveries: one ledger row, recorded once, the second waits and sees it|$f $(grep -o 'rec:.*' <<<"$out" | tr '\n' ' ')"; drop
  # R2 the async success holds the row; a late unpaid completion arrives meanwhile -> still fulfilled
  copy; out=$( (rec fulfilled evt_s checkout.session.async_payment_succeeded paid 2 & sleep 0.5; rec awaiting_payment evt_c checkout.session.completed unpaid 0; wait) 2>&1 ); f=$(led)
  [[ $f == "1:fulfilled review=false last=evt_s" && $out == *"rec:unchanged: fulfilled"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|R2 a late unpaid completion racing the async success cannot demote it|$f"; drop
  # R3 the unpaid completion holds the row; the async success waits, then transitions it
  copy; out=$( (rec awaiting_payment evt_c checkout.session.completed unpaid 2 & sleep 0.5; rec fulfilled evt_s checkout.session.async_payment_succeeded paid 0; wait) 2>&1 ); f=$(led)
  [[ $f == "1:fulfilled review=false last=evt_s" && $out == *"rec:awaiting_payment"* && $out == *"rec:fulfilled"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|R3 the async success waiting on an unpaid completion: awaiting_payment -> fulfilled|$f"; drop
  # R4/R5 a failure and a success at once (never expected from Stripe): one terminal state stands,
  # whichever committed first, and the contradiction is flagged for review -- in both orders
  copy; out=$( (rec payment_failed evt_f checkout.session.async_payment_failed unpaid 2 & sleep 0.5; rec fulfilled evt_s checkout.session.async_payment_succeeded paid 0; wait) 2>&1 ); f=$(led)
  [[ $f == "1:payment_failed review=true last=evt_s" && $out == *"rec:contradicted: payment_failed"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|R4 failure first, success racing it: payment_failed stands, needs_review|$f"; drop
  copy; out=$( (rec fulfilled evt_s checkout.session.async_payment_succeeded paid 2 & sleep 0.5; rec payment_failed evt_f checkout.session.async_payment_failed unpaid 0; wait) 2>&1 ); f=$(led)
  [[ $f == "1:fulfilled review=true last=evt_f" && $out == *"rec:contradicted: fulfilled"* ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|R5 success first, failure racing it: fulfilled stands, needs_review|$f"; drop
  # R6 two concurrent credit grants for one payment (two deliveries racing past the ledger read):
  # one block -- the database, not the webhook's read, is what makes it once
  copy; out=$( (grant_credits 2 & sleep 0.5; grant_credits 0; wait) 2>&1 )
  n=$("${PSQL[@]}" "$R" -c "select count(*)||':'||sum(sessions_total) from public.client_session_credits where payment_id='$P'")
  [[ $n == "1:5" && $(grep -c 'grant:done' <<<"$out") == 2 ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|R6 two deliveries granting credits at once: one block of 5, both answered|$n"; drop
fi

printf '%s\n' "$evidence"
printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-27} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
