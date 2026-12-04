#!/usr/bin/env bash
# Runs moderation_233_234_replay.sql (community report / block / delete-own and the admin moderation
# queue + append-only trail, every RLS rule as the real role) against a LOOPBACK scratch replay,
# plus two refusal rows (W0a/W0b: 233/234 refuse to apply without their prerequisites and create
# nothing). LOCAL EVIDENCE ONLY. Refuses any non-loopback target and any QA/production credential.
#
#   moderation_233_234_replay.sh              run against an existing replay ($QAX_DB, default lr)
#   moderation_233_234_replay.sh --build NNN  first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                             (219 = pre-fix: the FAIL rows are the defects; 234 = post-fix)
#   QAX_SKIP="185"                            with --build, leave these versions out
#                                             NOTE (Phase 6 WP3-C1): 231 refuses to apply without 185, so a build
#                                             skipping 185 must stop below 231 (e.g. --build 230).
#   QAX_EXTRA="a.sql b.sql"                   with --build, apply these files after the migrations
#   QAX_NO_W0=1                               skip the W0 rows (the mutation runner uses this)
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
  through="${2:?--build needs a migration version, e.g. 234}"
  "${PSQL[@]}" -c "drop database if exists $DB" -c "create database $DB" postgres >/dev/null
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$HERE/shim.sql" "$DB" >/dev/null 2>&1 || { echo "BUILD|shim.sql failed" >&2; exit 7; }
  "${PSQL[@]}" -v ON_ERROR_STOP=1 "$DB" >/dev/null <<'SQL' || { echo "BUILD|default privileges failed" >&2; exit 7; }
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
SQL
  skipped=""
  for f in "$REPO"/supabase/migrations/*.sql; do
    v="$(basename "$f")"; v="${v%%_*}"
    [[ "$v" > "$through" ]] && continue
    if [[ " ${QAX_SKIP:-} " == *" $v "* ]]; then skipped+=" $v"; continue; fi
    "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$DB" >/dev/null 2>&1 || { echo "BUILD|$(basename "$f") did not replay" >&2; exit 7; }
  done
  for x in ${QAX_EXTRA:-}; do
    "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$x" "$DB" >/dev/null 2>&1 || { echo "BUILD|extra $(basename "$x") did not apply" >&2; exit 7; }
  done
  echo "BUILT|$DB = shim + platform default privileges + migrations 000-$through${skipped:+ minus$skipped}${QAX_EXTRA:+ + $QAX_EXTRA}"
fi

out=$("${PSQL[@]}" -f "$HERE/moderation_233_234_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside the helpers failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL|INFO)\|' || true)

if [[ -z "${QAX_NO_W0:-}" ]]; then
  M233="$REPO/supabase/migrations/233_community_member_safety.sql"
  M234="$REPO/supabase/migrations/234_community_moderation_queue.sql"
  # W0a: 233 refuses to apply where 209's notifications.actor_id is missing, and creates nothing.
  R="${DB}_w0a_$$"
  if "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1; then
    "${PSQL[@]}" "$R" >/dev/null 2>&1 -c "drop table if exists public.moderation_actions cascade" \
      -c "drop table if exists public.community_blocks cascade" \
      -c "drop function if exists public.report_community_content(text,uuid,text,text)" \
      -c "alter table public.notifications drop column if exists actor_id cascade" || true
    err=$("${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$M233" "$R" 2>&1) || true   # the refusal IS the expected outcome
    n0=$("${PSQL[@]}" "$R" -c "select (to_regclass('public.community_blocks') is null and to_regprocedure('public.report_community_content(text,uuid,text,text)') is null)::text")
    [[ $err == *"requires migration 209"* && $n0 == true ]] && ok=PASS || ok=FAIL
    res+=$'\n'"$ok|W0a migration 233 refuses to apply without 209's notifications.actor_id, and creates nothing|nothing-created=$n0"
    "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1
  else
    res+=$'\n'"FAIL|W0a migration 233 refuses to apply without 209|could not copy $DB"
  fi
  # W0b: 234 refuses to apply where 233 is missing, and creates nothing.
  R="${DB}_w0b_$$"
  if "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1; then
    "${PSQL[@]}" "$R" >/dev/null 2>&1 -c "drop table if exists public.moderation_actions cascade" \
      -c "drop function if exists public.admin_act_on_reports(text,uuid,text,text)" \
      -c "alter table public.content_reports drop column if exists resolution_note cascade" || true
    err=$("${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$M234" "$R" 2>&1) || true
    n0=$("${PSQL[@]}" "$R" -c "select (to_regclass('public.moderation_actions') is null and to_regprocedure('public.admin_act_on_reports(text,uuid,text,text)') is null)::text")
    [[ $err == *"requires migration 233"* && $n0 == true ]] && ok=PASS || ok=FAIL
    res+=$'\n'"$ok|W0b migration 234 refuses to apply without 233, and creates nothing|nothing-created=$n0"
    "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1
  else
    res+=$'\n'"FAIL|W0b migration 234 refuses to apply without 233|could not copy $DB"
  fi
fi

printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -cE '^(PASS|FAIL)\|' || true)
(( n >= ${MIN_RESULTS:-77} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED ($(printf '%s\n' "$res" | grep -c '^INFO|' || true) INFO rows measured, not judged)"
