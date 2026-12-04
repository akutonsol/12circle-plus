# OD-42 drafts: what an ENDED or SUSPENDED coach may still read (NOT migrations, NOT approved)

Migration 231 made every coach_id-keyed read arm go through one function, `public.has_coached(client)`.
231's body keeps today's behaviour for ended and suspended relationships (the coach keeps reading the
rows keyed to it). These drafts redefine only that function. None is applied anywhere but a loopback
copy; the owner chooses (register row OD-42), then the chosen body becomes a numbered migration.

| Variant | File | Ended coach (cancelled) | Suspended coach | Never-active (pending/rejected/none) |
|---|---|---|---|---|
| V1 history read-only | (231 as authored) | reads keyed rows, writes nothing | reads keyed rows, writes nothing | nothing |
| V2 no access (register's proposed default) | `PROV_OD42_V2_no_access.sql` | nothing | nothing | nothing |
| V3 suspension keeps history, end does not | `PROV_OD42_V3_suspended_keeps_history.sql` | nothing | reads keyed rows, writes nothing | nothing |

Keyed rows = action_items, client_habits, client_nutrition_plans, client_schedules, coach_video_responses,
coaching_calls (the coach's own read arm), communications, goals, workout_feedback,
workout_program_assignments, weekly_feedback and predictions (program-author arms).
Unchanged in every variant: financial rows (payments, subscriptions, client_session_credits) stay readable
by the coach they name; the active-coach-gated tables (check-ins, workouts, sets, nutrition, weight,
measurements, photos, scores, profile, assessment) are readable only by the ACTIVE coach; conversations
and messages stay readable by both participants (a messaging decision, not part of OD-42).

Evidence (loopback): `OD42=none   QAX_DB=<db> supabase/tests/local/client_data_access_231_replay.sh --build 231`
(applies V2 after the build) and `OD42=history ...` (V1), `OD42=v3 ...` (V3).
Rollback of either draft: re-run 231's `CREATE OR REPLACE FUNCTION public.has_coached` block.
