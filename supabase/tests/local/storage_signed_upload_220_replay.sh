#!/usr/bin/env bash
# Runs storage_signed_upload_220_replay.sql against a LOOPBACK scratch replay. LOCAL EVIDENCE ONLY.
# Migration 220 (published exercise media can be bound to an immutable server copy) and owner item
# OD-43 (review 4 RV4-1: a signed upload is written as the Storage superuser, past RLS). Models the
# signed-upload write three ways (triggers do not fire / fire with no claims / fire with the
# signer's claims) and measures each OD-43 variant. OBS| rows are not counted.
# Refuses any non-loopback target and any QA/production credential.
#
#   storage_signed_upload_220_replay.sh [--build NNN] [--variant none|a|b|ab]
#     --build NNN   first (re)build $QAX_DB from shim.sql + migrations 000-NNN (NNN=219 gives the
#                   pre-220 replay, NNN=220 the post-fix one)
#     --variant V   run on a throw-away COPY of $QAX_DB (${QAX_DB}_v<V>, dropped afterwards) with
#                   variants/od43_a_require_bound_copies.sql (a), variants/od43_b_storage_objects_
#                   lock_trigger.sql (b) or both (ab) applied. Default none (runs on $QAX_DB itself).
#
#   exit 0 every assertion PASSed   1 an assertion FAILed   2 a credential is set
#   3 no server   5 psql failed   6 too few results   7 build/variant failed
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL QA_DIRECT_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:-lr}"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER|127.0.0.1 unreachable" >&2; exit 3; }

through=""; variant="none"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --build)   through="${2:?--build needs a migration version, e.g. 220}"; shift 2 ;;
    --variant) variant="${2:?--variant needs none|a|b|ab}"; shift 2 ;;
    *) echo "unknown argument $1" >&2; exit 7 ;;
  esac
done
case "$variant" in none|a|b|ab) ;; *) echo "unknown variant $variant" >&2; exit 7 ;; esac

if [[ -n "$through" ]]; then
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

RUNDB="$DB"
if [[ "$variant" != "none" ]]; then
  RUNDB="${DB}_v${variant}"
  "${PSQL[@]}" -c "drop database if exists $RUNDB" -c "create database $RUNDB template $DB" postgres >/dev/null \
    || { echo "VARIANT|could not copy $DB" >&2; exit 7; }
  trap '"${PSQL[@]}" -c "drop database if exists $RUNDB" postgres >/dev/null 2>&1 || true' EXIT
  [[ "$variant" == *a* ]] && { "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/variants/od43_a_require_bound_copies.sql" "$RUNDB" >/dev/null 2>&1 \
    || { echo "VARIANT|od43_a did not apply" >&2; exit 7; }; }
  [[ "$variant" == *b* ]] && { "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/variants/od43_b_storage_objects_lock_trigger.sql" "$RUNDB" >/dev/null 2>&1 \
    || { echo "VARIANT|od43_b did not apply" >&2; exit 7; }; }
  echo "VARIANT|$RUNDB = $DB + od43 variant $variant"
fi

out=$("${PSQL[@]}" -f "$HERE/storage_signed_upload_220_replay.sql" "$RUNDB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside the helpers failed" >&2; exit 5; fi
printf '%s\n' "$out" | grep -E '^OBS\|' || true
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL)\|' || true)
printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -c . || true)
(( n >= ${MIN_RESULTS:-54} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED"
