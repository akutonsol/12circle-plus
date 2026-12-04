#!/usr/bin/env bash
# Mutation check for migrations 235-240 against scoring_integrity_235_240_replay.sh. LOCAL ONLY.
# Each mutant removes ONE guard from a scratch copy of the committed migration text (every pattern must
# match exactly once, or the mutant is reported NOT-APPLIED), applies 235-240 (one of them mutated) to a
# throwaway copy of $QAX_DB, which must be built through 219 and NOT through 235+, and runs the harness
# (SQL rows + concurrency rows). A mutant is KILLED when at least one harness row FAILs. The harness never
# re-applies a migration file, so a mutant cannot be undone by the test itself. Committed files are never
# modified.
#
#   QAX_DB=<db built through 219> scoring_integrity_235_240_mutations.sh [MUTANT ...]
#   exit 0 every mutant killed   1 a mutant survived or did not apply   2 a credential is set   3 no server
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
for v in QA_DB_URL QA_DIRECT_DB_URL QA_URL QA_SERVICE QA_ANON QA_SERVICE_ROLE_KEY SUPABASE_SERVICE_ROLE_KEY DATABASE_URL SUPABASE_DB_URL; do
  [[ -n "${!v:-}" ]] && { echo "refusing: $v is set" >&2; exit 2; }
done
PSQL=(psql -h 127.0.0.1 -p "${QAX_PGPORT:-55433}" -U postgres -X -tA -q)
DB="${QAX_DB:?set QAX_DB to a replay built through 219}"; MUT="${DB}_mut_$$"
"${PSQL[@]}" -c 'select 1' postgres >/dev/null 2>&1 || { echo "NO-SERVER" >&2; exit 3; }
[[ "$("${PSQL[@]}" -c "select to_regclass('public.score_rules') is null" "$DB")" == t ]] || { echo "BASE|$DB already has 237" >&2; exit 3; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"; "${PSQL[@]}" -c "drop database if exists $MUT" postgres >/dev/null 2>&1' EXIT
cat > "$TMP/mutate.py" <<'PY'
import sys, os
W = sys.argv[2]
L = "    RAISE EXCEPTION"
M = {
 'M01_235_revoke':          ('235', [("REVOKE INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER, REFERENCES", "GRANT SELECT"), ("\n  FROM PUBLIC, anon, authenticated;", "\n  TO authenticated;")]),
 'M02_236_gate_off':        ('236', [("  IF v_build IS NULL OR v_build < v_policy.min_supported_build THEN", "  IF false THEN")]),
 'M03_236_missing_build':   ('236', [("  IF v_build IS NULL OR v_build < v_policy.min_supported_build THEN", "  IF v_build < v_policy.min_supported_build THEN")]),
 'M04_236_header_parse':    ('236', [("  IF v_build IS NULL OR v_build !~ '^[0-9]{1,9}$' THEN RETURN NULL; END IF;", "  IF v_build IS NULL THEN RETURN NULL; END IF;\n  v_build := substring(v_build from '^[0-9]+');")]),
 'M05_237_client_points':   ('237', [("VALUES (v_uid, v_rule.category, v_rule.action, v_rule.points, v_rule.ref_type, v_refid, v_key)", "VALUES (v_uid, v_rule.category, v_rule.action, p_points, v_rule.ref_type, v_refid, v_key)"), ("VALUES (v_uid, v_period, v_rule.points)", "VALUES (v_uid, v_period, p_points)"), ("VALUES (v_uid, v_period, v_cycle, v_rule.points)", "VALUES (v_uid, v_period, v_cycle, p_points)"), ("lifetime_score      = user_scores.lifetime_score + v_rule.points,", "lifetime_score      = user_scores.lifetime_score + p_points,")]),
 'M06_237_keyless':         ('237', [("  IF p_dedup_key IS NULL THEN\n    RAISE EXCEPTION 'award_points: % needs its key'", "  IF false THEN\n    RAISE EXCEPTION 'award_points: % needs its key'")]),
 'M07_237_no_lock':         ('237', [("  PERFORM pg_advisory_xact_lock(hashtextextended('award_points:' || v_uid::text, 0));\n\n  -- 1.", "\n  -- 1.")]),
 'M08_237_start_once':      ('237', [("             AND s.started_at > coalesce((SELECT max(e.created_at)", "             AND true OR s.started_at > coalesce((SELECT max(e.created_at)")]),
 'M09_237_completed':       ('237', [("WHERE s.user_id = v_uid AND s.workout_id = p_ref_id AND s.status = 'completed');", "WHERE s.user_id = v_uid AND s.workout_id = p_ref_id);")]),
 'M10_237_meal_owner':      ('237', [("                           WHERE m.user_id = v_uid AND m.id = p_ref_id::uuid);", "                           WHERE m.id = p_ref_id::uuid);")]),
 'M11_237_meal_unpaid':     ('237', [("             AND NOT EXISTS (SELECT 1 FROM public.score_events e\n                              WHERE e.user_id = v_uid AND e.dedup_key = 'meal:' || m.id::text)", "")]),
 'M12_237_habit_owner':     ('237', [("WHERE h.client_id = v_uid AND h.id::text = p_ref_id);", "WHERE h.id::text = p_ref_id);")]),
 'M13_237_habit_done_day':  ('237', [("          AND l.logged_date = v_day AND l.completed IS TRUE) THEN", "          AND l.completed IS TRUE) THEN")]),
 'M14_237_checkin_window':  ('237', [("                AND p_ref_id IN (SELECT to_char(date_trunc('week', v_today + o), 'YYYY-MM-DD')\n                                   FROM generate_series(-1, 1) o)\n", "\n")]),
 'M15_237_event_checkin':   ('237', [("                           AND r.checked_in_at IS NOT NULL\n", "\n")]),
 'M16_237_event_cancelled': ('237', [("                           AND r.status IS DISTINCT FROM 'cancelled');", "                           );")]),
 'M17_237_challenge_join':  ('237', [("WHERE cp.user_id = v_uid AND cp.challenge_id::text = p_ref_id);", "WHERE cp.challenge_id::text = p_ref_id);")]),
 'M18_237_challenge_target':('237', [("                           AND cp.current_progress >= coalesce(c.target_value, 1));", "                           );")]),
 'M19_237_challenge_nan':   ('237', [("                           AND cp.current_progress < 'Infinity'::numeric          -- not NaN / Infinity\n", "\n")]),
 'M20_237_item_completed':  ('237', [("WHERE a.client_id = v_uid AND a.id::text = p_ref_id AND a.status = 'completed');", "WHERE a.client_id = v_uid AND a.id::text = p_ref_id);")]),
 'M21_237_book_cancelled':  ('237', [("         WHERE c.client_id = v_uid\n           AND c.status IS DISTINCT FROM 'cancelled'\n", "         WHERE c.client_id = v_uid\n")]),
 'M22_237_book_owner':      ('237', [("         WHERE c.client_id = v_uid\n           AND c.status IS DISTINCT FROM 'cancelled'\n", "         WHERE true\n           AND c.status IS DISTINCT FROM 'cancelled'\n")]),
 'M23_237_attend_completed':('237', [("WHERE c.client_id = v_uid AND c.id::text = p_ref_id AND c.status = 'completed');", "WHERE c.client_id = v_uid AND c.id::text = p_ref_id AND c.status IS DISTINCT FROM 'cancelled');")]),
 'M24_237_day_window':      ('237', [("    FOR v_off IN -1 .. 1 LOOP", "    FOR v_off IN -4000 .. 30 LOOP")]),
 'M25_237_any_key':         ('237', [("  IF v_key IS NULL THEN\n    RAISE EXCEPTION 'award_points: the key is not this award''s key'", "  v_key := coalesce(v_key, p_dedup_key);\n  IF v_key IS NULL THEN\n    RAISE EXCEPTION 'award_points: the key is not this award''s key'")]),
 'M26_237_on_conflict':     ('237', [("  ON CONFLICT (user_id, dedup_key) WHERE dedup_key IS NOT NULL DO NOTHING\n  RETURNING id INTO v_event;", "  RETURNING id INTO v_event;")]),
 'M27_237_totals_on_dup':   ('237', [("  IF v_event IS NULL THEN\n    RETURN 0;", "  IF false THEN\n    RETURN 0;")]),
 'M28_237_ref_id_v02':      ('237', [("v_rule.points, v_rule.ref_type, v_refid, v_key)", "v_rule.points, coalesce(v_rule.ref_type, p_ref_type), coalesce(v_refid, p_ref_id), v_key)")]),
 'M29_237_gate_call':       ('237', [("  PERFORM public.assert_supported_app_build();             -- 236: a no-op unless the owner enforces it\n\n  SELECT * INTO v_rule", "\n  SELECT * INTO v_rule")]),
 'M30_237_penalty_size':    ('237', [("values (v_uid, v_rule.category, v_rule.action, -v_rule.points, null);", "values (v_uid, v_rule.category, v_rule.action, -p_points, null);"), ("set score = greatest(0, score_cycles.score - v_rule.points)", "set score = greatest(0, score_cycles.score - p_points)"), ("lifetime_score      = greatest(0, user_scores.lifetime_score - v_rule.points),", "lifetime_score      = greatest(0, user_scores.lifetime_score - p_points),")]),
 'M31_237_penalty_key':     ('237', [("values (v_uid, v_rule.category, v_rule.action, -v_rule.points, null);", "values (v_uid, v_rule.category, v_rule.action, -v_rule.points, p_dedup_key);")]),
 'M32_237_penalty_action':  ('237', [("where r.action = p_action and r.is_penalty;", "where r.is_penalty limit 1;")]),
 'M33_238_components':      ('238', [("    AND coalesce(community_points, 0) BETWEEN 0 AND 10) NOT VALID,", "    OR true) NOT VALID,")]),
 'M34_238_total_sum':       ('238', [("        total_score IS NULL\n     OR total_score =", "        true\n     OR total_score =")]),
 'M35_238_new_date':        ('238', [("  IF NEW.score_date IS NULL OR NEW.score_date NOT BETWEEN v_today - 1 AND v_today + 1 THEN", "  IF false THEN")]),
 'M36_238_old_row':         ('238', [("    IF OLD.score_date IS NULL OR OLD.score_date NOT BETWEEN v_today - 1 AND v_today + 1 THEN", "    IF false THEN")]),
 'M37_239_join_zero':       ('239', [("    IF coalesce(NEW.current_progress, 0) <> 0\n", "    IF false\n")]),
 'M38_239_fixed_challenge': ('239', [("  IF NEW.challenge_id IS DISTINCT FROM OLD.challenge_id OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN", "  IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN")]),
 'M39_239_joined_at':       ('239', [("    NEW.joined_at := now();\n", "\n")]),
 'M40_239_finite':          ('239', [("current_progress IS NULL OR (current_progress >= 0 AND current_progress < 'Infinity'::numeric)", "true")]),
 'M41_240_bind':            ('240', [("    NEW.session_id := v_open.id;\n", "\n")]),
 'M42_240_one_per_session': ('240', [("    IF EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = v_open.id) THEN\n      RETURN NULL;", "    IF false THEN\n      RETURN NULL;")]),
 'M43_240_retry':           ('240', [("     AND EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = v_last.id) THEN\n    RETURN NULL;", "     AND false THEN\n    RETURN NULL;")]),
 'M44_240_derive':          ('240', [("   WHERE NOT EXISTS (SELECT 1 FROM public.workout_logs l WHERE l.session_id = NEW.id)", "   WHERE false")]),
 'M45_240_duration_cap':    ('240', [("    NEW.duration_minutes := LEAST(", "    NEW.duration_minutes := GREATEST(")]),
 'M46_240_no_update':       ('240', [("FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));", "FOR ALL TO authenticated USING (user_id = (SELECT auth.uid()));"), ("REVOKE UPDATE, TRUNCATE, TRIGGER, REFERENCES", "REVOKE TRUNCATE, TRIGGER, REFERENCES")]),
 'M47_240_completed_at':    ('240', [("  NEW.completed_at := now();\n", "\n")]),
 'M48_240_client_session':  ('240', [("  NEW.session_id   := NULL;", "  NULL;")]),
}
name = sys.argv[1]
if name == 'list': print(' '.join(M)); sys.exit()
num, reps = M[name]
f = [x for x in os.listdir(W) if x.startswith(num + '_')][0]
s = open(os.path.join(W, f)).read()
for a, b in reps:
    if s.count(a) != 1: sys.exit(3)
    s = s.replace(a, b)
open(os.path.join(sys.argv[3], f), 'w').write(s)
PY
MIGDIR="$REPO/supabase/migrations"
list=("$@"); [[ ${#list[@]} -eq 0 ]] && read -ra list <<<"$(python3 "$TMP/mutate.py" list x)"
killed=0; survived=0; bad=0
for m in "${list[@]}"; do
  rm -rf "$TMP/m"; mkdir -p "$TMP/m"
  for f in "$MIGDIR"/23[5-9]_*.sql "$MIGDIR"/240_*.sql; do cp "$f" "$TMP/m/"; done
  python3 "$TMP/mutate.py" "$m" "$MIGDIR" "$TMP/m" || { echo "NOT-APPLIED|$m"; bad=$((bad+1)); continue; }
  "${PSQL[@]}" -c "drop database if exists $MUT" -c "create database $MUT template $DB" postgres >/dev/null 2>&1 || { echo "COPY-FAILED|$m"; bad=$((bad+1)); continue; }
  ok=1; for f in "$TMP/m"/23[5-9]_*.sql "$TMP/m"/240_*.sql; do "${PSQL[@]}" -v ON_ERROR_STOP=1 -f "$f" "$MUT" >/dev/null 2>&1 || ok=0; done
  [[ $ok == 1 ]] || { echo "NOT-APPLIED|$m (mutated migration did not apply)"; bad=$((bad+1)); continue; }
  out=$(QAX_DB=$MUT MIN_RESULTS=0 bash "$HERE/scoring_integrity_235_240_replay.sh" 2>&1)
  fails=$(grep -E '^FAIL\|' <<<"$out" | cut -d'|' -f2 | cut -d' ' -f1 | paste -sd' ' -)
  if [[ -n "$fails" ]]; then echo "KILLED|$m|$fails"; killed=$((killed+1))
  elif grep -q 'PSQL-ERROR' <<<"$out"; then echo "KILLED|$m|harness error: $(grep -m1 ERROR <<<"$out")"; killed=$((killed+1))
  else echo "SURVIVED|$m"; survived=$((survived+1)); fi
done
echo "MUTANTS killed=$killed survived=$survived not_applied=$bad"
(( survived == 0 && bad == 0 ))
