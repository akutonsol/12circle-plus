#!/usr/bin/env bash
# Test of RECONCILIATION_readonly.sql on LOOPBACK copies only. LOCAL EVIDENCE.
#   QAX_DB=<db through 219> [QAX_DB2=<db through 225>] reconciliation_test.sh
# On a copy of the 219 replay it commits a farmed member (client-chosen points, a fake workout, a cancelled call
# "attended", a timestamp meal) and an honest member, runs the report, and checks it (a) flags exactly the farmed
# member and the right reasons, (b) writes nothing (score tables byte-identical before/after), (c) runs on 225.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:?set QAX_DB to a replay built through 219}"; C="${DB}_recon_$$"
trap '"${PSQL[@]}" -c "drop database if exists $C" postgres >/dev/null 2>&1' EXIT
"${PSQL[@]}" -c "drop database if exists $C" -c "create database $C template $DB" postgres >/dev/null || exit 5
F=a6600000-0000-0000-0000-0000000000f1; H=a6600000-0000-0000-0000-0000000000f2; K=a6600000-0000-0000-0000-0000000000c1
"${PSQL[@]}" "$C" >/dev/null 2>&1 <<SQL
insert into auth.users(id,email) values ('$F','rc-farm@local'),('$H','rc-honest@local'),('$K','rc-coach@local');
update public.user_profiles set role='coach' where id='$K';
insert into public.coach_client_relationships(coach_id,client_id,status,initiated_by) values ('$K','$F','active','coach');
insert into public.workout_sessions(user_id,workout_id,workout_title,status,started_at) values ('$H','wk-h','Legs','completed',now());
insert into public.coaching_calls(id,client_id,coach_id,scheduled_at,status) values ('a6600000-0000-0000-0000-00000000ca11','$F','$K',now(),'scheduled');
update public.coaching_calls set status='cancelled' where id='a6600000-0000-0000-0000-00000000ca11';
insert into public.daily_scores(user_id,score_date,total_score) values ('$F',current_date,999999);
create function pg_temp.as_(u uuid, s text) returns void language plpgsql as \$\$ begin
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  set local role authenticated; execute s; reset role; end \$\$;
begin;
select pg_temp.as_('$F', \$q\$select public.award_points('workouts','workout_complete',1000000,'workout','wk-fake','workout_complete:wk-fake')\$q\$);
select pg_temp.as_('$F', \$q\$select public.award_points('coaching','attend_session',25,'call','a6600000-0000-0000-0000-00000000ca11','attend:a6600000-0000-0000-0000-00000000ca11')\$q\$);
select pg_temp.as_('$F', \$q\$select public.award_points('nutrition','meal_log',5,'meal','1764790000000001','meal:1764790000000001')\$q\$);
select pg_temp.as_('$H', \$q\$select public.award_points('workouts','workout_complete',25,'workout','wk-h','workout_complete:wk-h')\$q\$);
select pg_temp.as_('$H', \$q\$select public.award_points('nutrition','protein_goal',15,null,null,'protein:x')\$q\$);
commit;
SQL
sum(){ "${PSQL[@]}" "$C" -c "select md5(string_agg(t, ',' order by t)) from (select (e.*)::text t from public.score_events e union all select (u.*)::text from public.user_scores u union all select (c.*)::text from public.score_cycles c union all select (b.*)::text from public.user_badges b union all select (d.*)::text from public.daily_scores d) q"; }
before=$(sum)
out=$("${PSQL[@]}" -v top=10 -f "$HERE/RECONCILIATION_readonly.sql" "$C" 2>&1); rc=$?
after=$(sum)
res=""
chk(){ if eval "$2"; then res+="PASS|$1"$'\n'; else res+="FAIL|$1 :: $(tr '\n' ' ' <<<"$out" | cut -c1-300)"$'\n'; fi; }
chk "RC01 the report runs on a 219 database (no 222 objects needed)" '[[ $rc == 0 ]] && ! grep -q ERROR <<<"$out"'
chk "RC02 it writes nothing (score tables identical before/after)" '[[ "$before" == "$after" ]]'
chk "RC03 it flags the farmed member and only it" 'grep -q "^MEMBER|$F|" <<<"$out" && ! grep -q "^MEMBER|$H|" <<<"$out"'
chk "RC04 client-chosen points are reported (points_not_rule)" 'grep -q "^REASON|points_not_rule|1|" <<<"$out"'
chk "RC05 an attended cancelled call is reported (call_not_completed)" 'grep -q "^REASON|call_not_completed|1|" <<<"$out"'
chk "RC06 a legacy timestamp meal is reported for review (meal_timestamp_ref)" 'grep -q "^REASON|meal_timestamp_ref|1|" <<<"$out"'
chk "RC07 the honest member's self-reported award is counted as unverifiable, not unsupported" 'grep -q "^SECTION|events_self_reported_unverifiable|1" <<<"$out"'
chk "RC08 out-of-bounds daily_scores are sized (223 NOT VALID)" 'grep -q "^SECTION|daily_scores_outside_app_bounds|1" <<<"$out"'
chk "RC09 badges earned only by unsupported points are reported" 'n=$(grep "^SECTION|badges_not_supported|" <<<"$out" | cut -d"|" -f3); [[ ${n:-0} -ge 1 ]]'
if [[ -n "${QAX_DB2:-}" ]]; then
  o2=$("${PSQL[@]}" -f "$HERE/RECONCILIATION_readonly.sql" "$QAX_DB2" 2>&1); r2=$?
  if [[ $r2 == 0 ]] && ! grep -q ERROR <<<"$o2"; then res+="PASS|RC10 the report runs on a 225 database"$'\n'; else res+="FAIL|RC10 on 225: $o2"$'\n'; fi
fi
printf '%s' "$res"; printf '%s\n' "$out" | sed 's/^/  report: /' | head -30
! grep -q '^FAIL|' <<<"$res"
