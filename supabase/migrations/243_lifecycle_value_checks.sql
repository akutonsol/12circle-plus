-- Migration 243. Lifecycle status / kind columns accept only the values the code writes.
-- (Phase 5 architecture review R3, finding R3-11.)
--
-- AUTHORED, NOT APPLIED. Declared in supabase/expected_applied.json under
-- environments.qa.pending["243"]. Adds eleven CHECK constraints, every one NOT VALID: existing rows
-- are NOT checked by this migration; every row INSERTED or UPDATED afterwards is. No table, column,
-- policy, grant, function or data change. Depends on the columns as they stand at 000-242.
--
-- THE DEFECT (supabase/tests/local/lifecycle_checks_243_replay.sql; on 000-242 the C-rows FAIL)
--   71 status/kind/type columns carry no CHECK. A party with UPDATE on its own row writes any
--   string: R3's st.sql set a relationship to 'Active' and a call to 'done!', and the server rules
--   that key on exact values ('active', 'scheduled', ...) then silently stop matching the row.
--
-- ── BEFORE APPLYING (owner / admin, READ-ONLY, on QA and later production) ─────────────────
--   NOT VALID skips existing rows at ADD time, but Postgres re-checks the WHOLE NEW ROW on every
--   later UPDATE, so a legacy value outside a set below would make any later update of that row
--   fail (23514) -- even an update of another column. Run this first; every value it returns must
--   be in the set for its column, otherwise do NOT apply until the owner extends the set or the
--   data is corrected (a data decision, not taken here):
--     select 'coach_client_relationships.status' c, status v, count(*) from public.coach_client_relationships group by 2
--     union all select 'coach_client_relationships.activated_by', activated_by, count(*) from public.coach_client_relationships group by 2
--     union all select 'coach_client_relationships.cancelled_by', cancelled_by, count(*) from public.coach_client_relationships group by 2
--     union all select 'coaching_calls.status', status, count(*) from public.coaching_calls group by 2
--     union all select 'payments.status', status, count(*) from public.payments group by 2
--     union all select 'payments.kind', kind, count(*) from public.payments group by 2
--     union all select 'subscriptions.status', status, count(*) from public.subscriptions group by 2
--     union all select 'subscriptions.kind', kind, count(*) from public.subscriptions group by 2
--     union all select 'workout_program_assignments.status', status, count(*) from public.workout_program_assignments group by 2
--     union all select 'class_bookings.status', status, count(*) from public.class_bookings group by 2
--     union all select 'custom_exercises.submission_status', submission_status, count(*) from public.custom_exercises group by 2
--     order by 1, 2;
--   Once that is clean, `ALTER TABLE ... VALIDATE CONSTRAINT <name>` (one per constraint below)
--   proves the old rows too; VALIDATE takes only a SHARE UPDATE EXCLUSIVE lock.
--
-- ── EACH VALUE AND WHERE THE CODE WRITES IT (sets derived from the code, never invented) ───
--   coach_client_relationships.status   pending   column default; coach_relationship_service.dart
--                                                  requestCoach upsert
--                                       active    approveRequest (coach); 194/218 accept_coach_invite;
--                                                  204 activate_paid_relationship (webhook)
--                                       rejected  declineRequest (coach)
--                                       cancelled cancelCoach (client); cancel-subscription/index.ts;
--                                                  stripe-webhook/index.ts subscription.deleted
--                                       suspended the platform's state: 203 enforce_relationship_transitions
--                                                  ("a suspension is set and lifted by the platform")
--                                                  and 209's notification rules key on it
--   coach_client_relationships.activated_by  invite / system / coach / client -- the four arms of
--                                       193's set_relationship_activated_by() (server-owned); NULL
--                                       for rows that were never activated or predate 193
--   coach_client_relationships.cancelled_by  client / coach / platform (203 trigger, signed-in);
--                                       system (203 trigger, service path default); billing
--                                       (stripe-webhook/index.ts subscription.deleted); NULL
--   coaching_calls.status               scheduled (default; booking_screen.dart _book),
--                                       cancelled (booking_screen.dart _cancelBooking,
--                                       coach_availability_screen.dart _cancelSession), completed and
--                                       no_show (the coach's attendance record, 206; the set 011
--                                       declared for this table, whose CREATE was a no-op because
--                                       002 had already created it)
--   payments.status                     pending (create-checkout/index.ts:285,351), paid
--                                       (stripe-webhook/checkout_fulfilment.mjs:267,291), failed
--                                       (checkout_fulfilment.mjs:177)
--   payments.kind                       event_ticket (default; create-checkout:281), package
--                                       (create-checkout:345)
--   subscriptions.status                Stripe's subscription status enum, written verbatim by
--                                       stripe-webhook (subStatusFields) and checkout_fulfilment:
--                                       incomplete (column default), incomplete_expired, trialing,
--                                       active, past_due, canceled, unpaid, paused;
--                                       cancel-subscription writes canceled
--   subscriptions.kind                  coach, coach_plan, self_guided, ai_guided, package_monthly
--                                       (checkout_fulfilment.mjs isSubscription; create-checkout
--                                       metadata.kind)
--   workout_program_assignments.status  active (default; coach_program_service.dart assignProgram,
--                                       generate_client_plan), replaced (assignProgram), superseded
--                                       (generate_client_plan 048/052/077/121 supersedes the active
--                                       assignment -- added on integration review IR-1); NULL
--   class_bookings.status               confirmed / waitlisted (188 class_bookings_assign_seat),
--                                       cancelled (live_class_service.dart cancel); NULL
--   custom_exercises.submission_status  pending / approved / rejected (custom_exercise_service.dart
--                                       approve/reject; exercise_detail_model.dart documents
--                                       null | pending | approved | rejected); NULL
--
-- RECORDED, NOT NORMALISED: subscriptions spell it 'canceled' (Stripe's spelling, written verbatim);
--   coach_client_relationships, coaching_calls and class_bookings spell it 'cancelled'. Both are
--   kept exactly as written; unifying them is a data + code change for the owner.
--
-- LEFT OUT (value set ambiguous in the code -- listed in the R3-11 report, no constraint here):
--   event_registrations.status (the app writes 'confirmed', the webhook and default 'registered',
--   205 names an unwritten 'cancelled'); coach_invites.status (the dashboard reads an 'expired'
--   nobody writes); coaching_calls.call_type (a coach's own call takes "any shape", 206); and the
--   other status/kind/type columns R3 counted, which were not derived here.
--
-- Rollback: ALTER TABLE ... DROP CONSTRAINT IF EXISTS <name>, for each name below.

BEGIN;

ALTER TABLE public.coach_client_relationships DROP CONSTRAINT IF EXISTS coach_client_relationships_status_check_243;
ALTER TABLE public.coach_client_relationships ADD CONSTRAINT coach_client_relationships_status_check_243
  CHECK (status IN ('pending', 'active', 'rejected', 'cancelled', 'suspended')) NOT VALID;

ALTER TABLE public.coach_client_relationships DROP CONSTRAINT IF EXISTS coach_client_relationships_activated_by_check_243;
ALTER TABLE public.coach_client_relationships ADD CONSTRAINT coach_client_relationships_activated_by_check_243
  CHECK (activated_by IS NULL OR activated_by IN ('invite', 'system', 'coach', 'client')) NOT VALID;

ALTER TABLE public.coach_client_relationships DROP CONSTRAINT IF EXISTS coach_client_relationships_cancelled_by_check_243;
ALTER TABLE public.coach_client_relationships ADD CONSTRAINT coach_client_relationships_cancelled_by_check_243
  CHECK (cancelled_by IS NULL OR cancelled_by IN ('client', 'coach', 'platform', 'system', 'billing')) NOT VALID;

ALTER TABLE public.coaching_calls DROP CONSTRAINT IF EXISTS coaching_calls_status_check_243;
ALTER TABLE public.coaching_calls ADD CONSTRAINT coaching_calls_status_check_243
  CHECK (status IN ('scheduled', 'completed', 'cancelled', 'no_show')) NOT VALID;

ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS payments_status_check_243;
ALTER TABLE public.payments ADD CONSTRAINT payments_status_check_243
  CHECK (status IN ('pending', 'paid', 'failed')) NOT VALID;

ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS payments_kind_check_243;
ALTER TABLE public.payments ADD CONSTRAINT payments_kind_check_243
  CHECK (kind IN ('event_ticket', 'package')) NOT VALID;

ALTER TABLE public.subscriptions DROP CONSTRAINT IF EXISTS subscriptions_status_check_243;
ALTER TABLE public.subscriptions ADD CONSTRAINT subscriptions_status_check_243
  CHECK (status IN ('incomplete', 'incomplete_expired', 'trialing', 'active', 'past_due',
                    'canceled', 'unpaid', 'paused')) NOT VALID;

ALTER TABLE public.subscriptions DROP CONSTRAINT IF EXISTS subscriptions_kind_check_243;
ALTER TABLE public.subscriptions ADD CONSTRAINT subscriptions_kind_check_243
  CHECK (kind IN ('coach', 'coach_plan', 'self_guided', 'ai_guided', 'package_monthly')) NOT VALID;

ALTER TABLE public.workout_program_assignments DROP CONSTRAINT IF EXISTS workout_program_assignments_status_check_243;
ALTER TABLE public.workout_program_assignments ADD CONSTRAINT workout_program_assignments_status_check_243
  CHECK (status IS NULL OR status IN ('active', 'replaced', 'superseded')) NOT VALID;

ALTER TABLE public.class_bookings DROP CONSTRAINT IF EXISTS class_bookings_status_check_243;
ALTER TABLE public.class_bookings ADD CONSTRAINT class_bookings_status_check_243
  CHECK (status IS NULL OR status IN ('confirmed', 'waitlisted', 'cancelled')) NOT VALID;

ALTER TABLE public.custom_exercises DROP CONSTRAINT IF EXISTS custom_exercises_submission_status_check_243;
ALTER TABLE public.custom_exercises ADD CONSTRAINT custom_exercises_submission_status_check_243
  CHECK (submission_status IS NULL OR submission_status IN ('pending', 'approved', 'rejected')) NOT VALID;

COMMIT;
