#!/usr/bin/env bash
# Mutation check for migrations 233-234 against moderation_233_234_replay.sql. LOCAL ONLY.
# Each mutant removes or weakens ONE guard in a throwaway copy of $QAX_DB (which must already be
# built through 234): a policy/trigger is dropped or re-created permissive, or ONE pattern in a
# function's live definition (pg_get_functiondef) is replaced -- the pattern must occur exactly
# once or the mutant is reported NOT-APPLIED. The committed migration files are never re-applied
# (re-applying the file would restore the guard and the mutant would survive vacuously).
# A mutant is KILLED when every row it declares FAILs (other rows may fail too: listed as extra).
# Two guards are held twice and are mutated together with their twin, by design:
#   G04 (deleted_at) is held by the guard trigger AND by "deleted content is gone" (an UPDATE's new
#   row must stay readable), so MU01 (trigger only) declares G01-G03;
#   B07 (removing another's block) is held by the DELETE policy AND the SELECT policy, so MU25
#   widens both.
#
#   QAX_DB=<db built through 234> moderation_233_234_mutations.sh
#   exit 0 every mutant killed   1 a mutant survived or did not apply   2 a credential is set   3 no server
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:?set QAX_DB to a replay built through 234}"; MUT="${DB}_mut_$$"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER" >&2; exit 3; }
trap '"${PSQL[@]}" -c "drop database if exists $MUT" postgres >/dev/null 2>&1' EXIT

# fn_mut <regprocedure> <pattern> <replacement>: replace ONE occurrence in the live definition.
fn_mut() {
  cat <<SQL
do \$m\$ declare d text; n text; c int; begin
  d := pg_get_functiondef('$1'::regprocedure);
  c := (length(d) - length(replace(d, \$p\$$2\$p\$, ''))) / length(\$p\$$2\$p\$);
  if c <> 1 then raise exception 'mutant pattern found % times', c; end if;
  n := replace(d, \$p\$$2\$p\$, \$p\$$3\$p\$);
  execute n;
end \$m\$;
SQL
}

declare -a NAMES SQLS EXPECT
add() { NAMES+=("$1"); EXPECT+=("$2"); SQLS+=("$3"); }

add MU01_guard_posts      "G01 G02 G03" 'drop trigger trg_community_content_guard on public.community_posts;'
add MU02_guard_comment_move "G05" "$(fn_mut 'public.community_content_guard()' "IF TG_TABLE_NAME = 'post_comments'" "IF false AND TG_TABLE_NAME = 'post_comments'")"
add MU03_deleted_gone     "D02" 'drop policy "deleted content is gone" on public.community_posts;'
add MU04_blocked_posts    "B02 B09" 'drop policy "blocked authors are not shown" on public.community_posts;'
add MU05_blocked_comments "B02" 'drop policy "blocked authors are not shown" on public.post_comments;'
add MU06_comments_follow  "D04 M06b" 'drop policy "comments follow their post" on public.post_comments;'
add MU07_comment_readable "B10 M06c" 'drop policy "comment on a readable post" on public.post_comments;'
add MU08_react_readable   "B10" 'drop policy "react to a readable post" on public.post_reactions;'
add MU09_direct_delete    "D06" 'drop policy "direct delete only in hard-delete mode" on public.community_posts;'
add MU10_notif_block      "B08" 'drop policy "community notifications from a blocked member are not shown" on public.notifications;'
add MU11_notif_scope      "B09" "drop policy \"community notifications from a blocked member are not shown\" on public.notifications;
create policy \"mutant: every notification from a blocked member hidden\" on public.notifications as restrictive for select to authenticated
  using (actor_id is null or not exists (select 1 from public.community_blocks b where b.blocker_id = notifications.recipient_id and b.blocked_id = notifications.actor_id));"
add MU12_delete_author    "D05 D10" "$(fn_mut 'public.delete_own_community_content(text,uuid)' 'IF v_author IS DISTINCT FROM v_uid THEN' 'IF false THEN')"
add MU13_delete_soft      "D01 D06" "create or replace function public.community_delete_mode() returns text language sql immutable set search_path = public, pg_temp as \$f\$ select 'hard'::text \$f\$;"
add MU14_report_trigger   "R01 R08 R09 R11 R15" 'drop trigger trg_content_reports_file on public.content_reports;'
add MU15_report_self      "R08" "$(fn_mut 'public.content_reports_file()' 'AND v_author IS NOT DISTINCT FROM NEW.reporter_id THEN' 'AND false THEN')"
add MU16_report_open      "R06" "grant insert on table public.content_reports to authenticated;
$(fn_mut 'public.content_reports_file()' 'IF NEW.resolved_at IS NOT NULL OR NEW.resolved_by IS NOT NULL' 'IF false AND NEW.resolved_by IS NOT NULL')"
add MU17_report_colgrant  "R07" 'grant select on table public.content_reports to authenticated;'
add MU18_report_once_open "R02b" 'drop index public.content_reports_one_open_per_reporter;'
add MU19_report_inactive  "R12a" "$(fn_mut 'public.content_reports_file()' 'WHERE r.code = NEW.reason_code AND r.active' 'WHERE r.code = NEW.reason_code')"
add MU20_report_gone      "R15" "$(fn_mut 'public.content_reports_file()' 'IF NOT FOUND OR v_gone IS NOT NULL THEN' 'IF NOT FOUND THEN')"
add MU21_report_length    "R11" "alter table public.content_reports drop constraint content_reports_reason_length;
$(fn_mut 'public.content_reports_file()' 'IF NEW.reason IS NOT NULL AND char_length(NEW.reason) > 1000 THEN' 'IF false THEN')"
add MU22_reasons_active   "R00" 'drop policy "members read the active reasons" on public.content_report_reasons;
create policy "mutant: all reasons" on public.content_report_reasons for select to authenticated using (true);'
add MU23_blocks_insert_as "B05" 'drop policy "members block as themselves" on public.community_blocks;
create policy "mutant: block as anyone" on public.community_blocks for insert to authenticated with check (true);'
add MU24_blocks_read      "B04" 'drop policy "members read their own blocks" on public.community_blocks;
create policy "mutant: read all blocks" on public.community_blocks for select to authenticated using (true);'
add MU25_blocks_delete    "B07" 'drop policy "members remove their own blocks" on public.community_blocks;
create policy "mutant: remove any block" on public.community_blocks for delete to authenticated using (true);
drop policy "members read their own blocks" on public.community_blocks;
create policy "mutant: read all blocks" on public.community_blocks for select to authenticated using (true);'
add MU26_queue_gate       "M01" "$(fn_mut 'public.admin_moderation_queue(integer)' "OR NOT public.admin_can('Community', 'view')" '')"
add MU27_act_gate         "M04b" "$(fn_mut 'public.admin_act_on_reports(text,uuid,text,text)' "IF NOT public.admin_can('Community', 'update') THEN" 'IF false THEN')"
add MU28_act_user_only_dismiss "M12" "$(fn_mut 'public.admin_act_on_reports(text,uuid,text,text)' "IF p_target_type = 'user' AND p_action <> 'dismiss' THEN" 'IF false THEN')"
add MU29_act_resolves     "M06 M07" "$(fn_mut 'public.admin_act_on_reports(text,uuid,text,text)' 'WHERE target_type = p_target_type AND target_id = p_target_id AND resolved_at IS NULL;' 'WHERE false;')"
add MU30_trail_read       "M02" 'drop policy "admin layer reads the moderation trail" on public.moderation_actions;
create policy "mutant: anyone reads the trail" on public.moderation_actions for select to authenticated using (true);'
add MU31_trail_append_only "M13" 'drop trigger trg_moderation_actions_append_only on public.moderation_actions;'
add MU32_trail_content    "M07 M09 M14" 'drop trigger trg_moderation_actions_content on public.community_posts;'
add MU33_trail_report     "M07 M10 M15" 'drop trigger trg_moderation_actions_report on public.content_reports;'
add MU34_trail_hard_delete "H01" 'drop trigger trg_moderation_actions_content_delete on public.community_posts;'
add MU35_report_snapshot  "R01" "$(fn_mut 'public.content_reports_file()' 'NEW.target_snapshot  := left(v_text, 4000);' 'NULL;')"

bad=0; n=${#NAMES[@]}
for i in "${!NAMES[@]}"; do
  m=${NAMES[$i]}
  "${PSQL[@]}" -c "drop database if exists $MUT" -c "create database $MUT template $DB" postgres >/dev/null 2>&1 || { echo "COPY-FAILED|$m"; bad=1; continue; }
  if ! err=$(printf '%s\n' "${SQLS[$i]}" | "${PSQL[@]}" -v ON_ERROR_STOP=1 "$MUT" 2>&1); then
    echo "NOT-APPLIED|$m|${err:0:160}"; bad=1; continue
  fi
  out=$(QAX_DB=$MUT QAX_NO_W0=1 bash "$HERE/moderation_233_234_replay.sh" 2>&1)
  fails=" $(grep '^FAIL|' <<<"$out" | cut -d'|' -f2 | tr '\n' ' ')"
  missing=""
  for e in ${EXPECT[$i]}; do [[ "$fails" == *" $e "* ]] || missing+=" $e"; done
  extra=""
  for f in $fails; do [[ " ${EXPECT[$i]} " == *" $f "* ]] || extra+=" $f"; done
  if [[ -z "$missing" && -n "${fails// /}" ]]; then
    echo "KILLED|$m|declared:${EXPECT[$i]}|extra:${extra:- none}"
  else
    echo "SURVIVED|$m|declared rows that did not FAIL:${missing:- (no FAIL at all)}|failed:${fails}"; bad=1
  fi
done
(( n >= 35 )) || { echo "TOO-FEW|$n mutants" >&2; exit 1; }
(( bad == 0 )) && echo "ALL $n MUTANTS KILLED"
exit $bad
