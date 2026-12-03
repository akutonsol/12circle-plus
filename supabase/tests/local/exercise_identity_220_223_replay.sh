#!/usr/bin/env bash
# Runs exercise_identity_220_223_replay.sql against a LOOPBACK scratch replay. LOCAL EVIDENCE ONLY.
# Refuses any non-loopback target and any QA/production credential.
#
#   exercise_identity_220_223_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   exercise_identity_220_223_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations
#                                                    000-NNN, loading exercise_identity_220_223_legacy.sql
#                                                    (rows written the way the app writes them today)
#                                                    after 219 and BEFORE 220, so 220's backfill meets
#                                                    them. NNN=219 is the pre-fix replay -- the 220-223
#                                                    rows FAIL, which is the reproduction -- and NNN=223
#                                                    the post-fix one.
#   After a --build through >= 222 it also proves 222's refusal: on a throw-away copy with a
#   duplicated platform slug, applying 222 must fail and create nothing (row SG04).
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

apply_range() {  # $1 = from (exclusive), $2 = through (inclusive)
  for f in "$REPO"/supabase/migrations/*.sql; do
    v="$(basename "$f")"; v="${v%%_*}"
    [[ "$v" > "$1" ]] || continue
    [[ "$v" > "$2" ]] && continue
    "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$DB" >/dev/null 2>&1 || { echo "BUILD|$(basename "$f") did not replay" >&2; exit 7; }
  done
}

through=""
if [[ "${1:-}" == "--build" ]]; then
  through="${2:?--build needs a migration version, e.g. 222}"
  "${PSQL[@]}" -c "drop database if exists $DB" -c "create database $DB" postgres >/dev/null
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/shim.sql" "$DB" >/dev/null 2>&1 || { echo "BUILD|shim.sql failed" >&2; exit 7; }
  "${PSQL[@]}" -v ON_ERROR_STOP=1 "$DB" >/dev/null <<'SQL' || { echo "BUILD|default privileges failed" >&2; exit 7; }
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
SQL
  pre="$through"; [[ "$pre" > "219" ]] && pre="219"
  apply_range "" "$pre"
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/exercise_identity_220_223_legacy.sql" "$DB" >/dev/null 2>&1 \
    || { echo "BUILD|legacy fixture failed" >&2; exit 7; }
  apply_range "$pre" "$through"
  echo "BUILT|$DB = shim + platform default privileges + migrations 000-$pre + legacy fixture + migrations to $through"
fi

out=$("${PSQL[@]}" -f "$HERE/exercise_identity_220_223_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside the helpers failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)

# SG04: 222 refuses, and creates nothing, when a platform slug is duplicated.
if [[ -n "$through" && ! "$through" < "222" ]]; then
  P="${DB}_sg04"
  "${PSQL[@]}" -c "drop database if exists $P" -c "create database $P template $DB" postgres >/dev/null 2>&1
  "${PSQL[@]}" "$P" >/dev/null 2>&1 <<'SQL'
drop index if exists public.uq_custom_exercises_platform_slug;
alter table public.custom_exercises drop constraint if exists custom_exercises_platform_slug_present;
insert into public.custom_exercises(coach_id,name,slug,visibility,submission_status) values (null,'Push-Up again','push-up','global','approved');
SQL
  if "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$REPO/supabase/migrations/222_platform_exercise_slug_unique.sql" "$P" >/dev/null 2>&1; then
    sg="FAIL|SG04|222 applied over a duplicated platform slug"
  else
    idx=$("${PSQL[@]}" -c "select count(*) from pg_indexes where indexname='uq_custom_exercises_platform_slug'" "$P")
    [[ "$idx" == "0" ]] && sg="PASS|SG04|222 refuses a duplicated platform slug and creates nothing" \
                        || sg="FAIL|SG04|222 failed but left the index ($idx)"
  fi
  "${PSQL[@]}" -c "drop database if exists $P" postgres >/dev/null 2>&1
  res=$(printf '%s\n%s\n' "$res" "$sg")
fi

printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-68} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
