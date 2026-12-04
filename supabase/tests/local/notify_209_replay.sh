#!/usr/bin/env bash
# Runs notify_209_replay.sql (every path that creates a notification, arm by arm) against a LOOPBACK
# scratch replay, plus one static row: every notification type the Flutter app sends to another
# member has a server template in migration 209. LOCAL EVIDENCE ONLY.
# Refuses any non-loopback target and any QA/production credential.
#
#   notify_209_replay.sh                 run against an existing replay ($QAX_DB, default lr)
#   notify_209_replay.sh --build NNN     first (re)build $QAX_DB from shim.sql + migrations 000-NNN
#                                        (208 = pre-fix: the FAIL rows are the defects; 209 = post-fix)
#   QAX_SKIP="185"                       with --build, leave these versions out (QA does not have 182-186)
#                                        NOTE (Phase 6 WP3-C1): 231 refuses to apply without 185, so a build
#                                        skipping 185 must stop below 231 (e.g. --build 230).
#   QAX_EXTRA="a.sql b.sql"              with --build, apply these files after the migrations (e.g. a draft)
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
  through="${2:?--build needs a migration version, e.g. 209}"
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

out=$("${PSQL[@]}" -f "$HERE/notify_209_replay.sql" "$DB" 2>&1) || { echo "PSQL-ERROR" >&2; exit 5; }
if grep -q 'ERROR' <<<"$out"; then grep 'ERROR' <<<"$out" | head -5 >&2; echo "PSQL-ERROR|a statement outside the helpers failed" >&2; exit 5; fi
res=$(printf '%s\n' "$out" | grep -E '^(PASS|FAIL|INFO)\|' || true)

# STATIC: every type a Flutter writer sends (a `'type': '...'` inside a notifications insert, or a
# notifyUser(type: ...)) is either a server template in 209's notification_member_template or is
# only ever sent to the writer itself (insertTestNotification). A new writer whose type the server
# does not know would be refused silently (the writers are best-effort): this row turns red first.
M205="${M205:-$REPO/supabase/migrations/209_notification_authorization.sql}"
app_types=$(cd "$REPO/apps/mobile/lib" && grep -rhoE -A8 "from\('notifications'\)\.insert\(\{" --include='*.dart' . 2>/dev/null \
  | grep -oE "'type' *: *'[a-z_]+'" | grep -oE "'[a-z_]+'$" | tr -d "'" ; \
  cd "$REPO/apps/mobile/lib" && grep -rhoE -A3 "notifyUser\(" --include='*.dart' . | grep -oE "type: *'[a-z_]+'" | grep -oE "'[a-z_]+'" | tr -d "'")
app_types=$(printf '%s\n' "$app_types" | sort -u | grep . || true)
missing=""; n_app=0
for t in $app_types; do
  n_app=$((n_app+1))
  grep -qE "WHEN '$t' THEN" "$M205" 2>/dev/null || missing+=" $t"
done
if (( n_app >= 14 )) && [[ -z "$missing" ]]; then
  res+=$'\n'"PASS|APP-00 every notification type the Flutter app sends to another member has a server template|types=$n_app"
else
  res+=$'\n'"FAIL|APP-00 every notification type the Flutter app sends to another member has a server template|types=$n_app missing:${missing:- none}"
fi


# Phase 5 integration (IR-6): 209 now refuses to apply once 227's detect_pr_on_set_log body is live, by
# design. W0 and B0 re-apply 209 to a THROWAWAY copy of the top build to test 209's own refusal and
# backfill, so each copy first gets a PR-function body without 227's marker -- the state of a database
# before 227. The guard itself and every assertion below are unchanged.
pre227(){ "${PSQL[@]}" "$1" >/dev/null 2>&1 -c "create or replace function public.detect_pr_on_set_log() returns trigger language plpgsql as \$f\$ begin return NEW; end \$f\$" || true; }

# W0: 209 refuses to apply where 193's activated_by is missing, and creates nothing (throwaway copy).
R="${DB}_w0_$$"
if "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1; then
  pre227 "$R"
  "${PSQL[@]}" "$R" >/dev/null 2>&1 -c "drop trigger if exists trg_notifications_member_insert on public.notifications" \
    -c "drop function if exists public.notification_member_template(text,uuid,text)" \
    -c "alter table public.coach_client_relationships drop column if exists activated_by cascade" || true
  err=$("${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$M205" "$R" 2>&1) || true   # the refusal IS the expected outcome
  n0=$("${PSQL[@]}" "$R" -c "select count(*) from pg_proc where proname='notification_member_template'")
  [[ $err == *"requires migration 193"* && $n0 == 0 ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|W0 migration 209 refuses to apply without 193's activated_by, and creates nothing|fn=$n0"
  "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1
else
  res+=$'\n'"FAIL|W0 migration 209 refuses to apply without 193's activated_by|could not copy $DB"
fi

# B0 (Phase 5, R2-2): 209's was_active backfill marks exactly the rows that were active before it
# applied -- active, suspended, or activated since 193 -- and not a withdrawn or rejected request.
# Throwaway copy: three "legacy" rows written with the trigger off, then 209 re-applied.
R="${DB}_b0_$$"
if "${PSQL[@]}" -c "drop database if exists $R" -c "create database $R template $DB" postgres >/dev/null 2>&1; then
  "${PSQL[@]}" "$R" >/dev/null 2>&1 <<'SQL' || true
insert into auth.users(id,email) values ('a2050000-0000-0000-0000-0000000000f1','n205-b0-a@local'),('a2050000-0000-0000-0000-0000000000f2','n205-b0-b@local'),
  ('a2050000-0000-0000-0000-0000000000f3','n205-b0-c@local'),('a2050000-0000-0000-0000-0000000000f4','n205-b0-d@local'),('a2050000-0000-0000-0000-0000000000f9','n205-b0-k@local');
update public.user_profiles set role='coach' where id='a2050000-0000-0000-0000-0000000000f9';
alter table public.coach_client_relationships disable trigger user;
insert into public.coach_client_relationships(client_id,coach_id,status,initiated_by,activated_by,was_active) values
 ('a2050000-0000-0000-0000-0000000000f1','a2050000-0000-0000-0000-0000000000f9','active','client',null,false),
 ('a2050000-0000-0000-0000-0000000000f2','a2050000-0000-0000-0000-0000000000f9','cancelled','coach','client',false),
 ('a2050000-0000-0000-0000-0000000000f3','a2050000-0000-0000-0000-0000000000f9','cancelled','client',null,false),
 ('a2050000-0000-0000-0000-0000000000f4','a2050000-0000-0000-0000-0000000000f9','rejected','client',null,false);
alter table public.coach_client_relationships enable trigger user;
SQL
  pre227 "$R"
  "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$M205" "$R" >/dev/null 2>&1 && ap=ok || ap=failed
  b0=$("${PSQL[@]}" "$R" -c "select string_agg(right(client_id::text,2)||'='||was_active, ',' order by client_id) from public.coach_client_relationships where coach_id='a2050000-0000-0000-0000-0000000000f9'")
  [[ $ap == ok && $b0 == "f1=true,f2=true,f3=false,f4=false" ]] && ok=PASS || ok=FAIL
  res+=$'\n'"$ok|B0 209's was_active backfill marks the active and once-activated rows, not a withdrawn or rejected request|apply=$ap $b0"
  "${PSQL[@]}" -c "drop database if exists $R" postgres >/dev/null 2>&1
else
  res+=$'\n'"FAIL|B0 209's was_active backfill|could not copy $DB"
fi

printf '%s\n' "$res"
n=$(printf '%s\n' "$res" | grep -cE '^(PASS|FAIL)\|' || true)
(( n >= ${MIN_RESULTS:-76} )) || { echo "TOO-FEW|$n results" >&2; exit 6; }
! printf '%s\n' "$res" | grep -q '^FAIL|' || exit 1
echo "ALL $n PASSED ($(printf '%s\n' "$res" | grep -c '^INFO|') INFO rows measured, not judged)"
