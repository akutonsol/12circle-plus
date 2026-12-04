-- relationship_reconciliation_detect_readonly.sql -- READ-ONLY detector of coach-client relationships
-- whose state disagrees with their billing, their parties or their own end record.
-- (Phase 5 WS3 goal 4.) It changes NOTHING: it refuses to run unless the transaction is READ ONLY
-- and no end-user JWT is set, creates no object (no temp table, no view), and prints ids and
-- classes only -- never names, emails or reason text.
--
-- FOR AN AUTHORISED OPERATOR, LATER, ON QA (not run by the author; loopback only so far):
--   PGOPTIONS='-c default_transaction_read_only=on' psql "<QA read-only URL>" -X -v ON_ERROR_STOP=1 \
--     -f supabase/scripts/relationship_reconciliation_detect_readonly.sql > recon_<date>.txt
-- STOP and report if the FACTS row says role_bypasses_rls = false: under RLS every count is partial
-- (false negatives), which is worse than not running it.
-- Works on QA's declared state (000-192, 182-186 excluded) and on the candidate: columns added later
-- (193 activated_by) are read through to_jsonb(), so a missing column reads as NULL, not an error.
--
-- CLASSES (one output row per finding; `severity` is triage only, every action is owner review):
--   TWO_LIVE_COACH_SCOPED      high    >= 2 still-paying coach-scoped subscriptions (coach,
--                                      package_monthly) for one client/coach pair (OD-27)
--   ENDED_WITH_LIVE_SUB        high    relationship cancelled/rejected/pending while a coach-scoped
--                                      subscription for the pair still pays (billing without coaching)
--   SUSPENDED_WITH_LIVE_SUB    medium  suspended (option C) while still paying (option C decision 3)
--   LIVE_SUB_NO_RELATIONSHIP   high    a still-paying coach-scoped subscription with no relationship row
--   ACTIVE_SUB_ENDED           medium  active relationship whose coach-scoped subscription(s) all ended
--                                      and no later one-time paid package explains it (a missed
--                                      `deleted` end, or a client restore after it -- review per row)
--   ACTIVE_PAID_NO_MONEY       medium  active, activated_by = 'system' (paid path, 193+), with no
--                                      subscription and no paid payment for the pair at all
--   ACTIVE_WITH_END_RECORD     medium  active but cancelled_at / cancelled_by still set
--   CANCELLED_NO_END_TIME      medium  cancelled with no cancelled_at (A-7: 204 re-activates it on any
--                                      purchase)
--   SELF_RELATIONSHIP          high    coach_id = client_id (A-1 / R1-8)
--   COACH_NOT_A_COACH          high    an active/pending/suspended row whose coach profile is not role
--                                      'coach' (B5 / review 1 F1 shape)
--   UNKNOWN_STATUS             medium  status outside the known set (A-14)
--   INVITE_ROW_NOT_ACTIVE      low     the relationship was created by an invite that is 'accepted' but
--                                      the row is not active (ended later: expected; listed for G-1 review)
--   CLIENT_MULTI_ACTIVE        info    one client with more than one active coach (product question)
--   CREDITS_NO_RELATIONSHIP    low     unused session credits for a pair that has no relationship row

\set ON_ERROR_STOP on

DO $guard$
BEGIN
  IF current_setting('transaction_read_only') <> 'on' THEN
    RAISE EXCEPTION 'relationship reconciliation detector: run it in a READ ONLY transaction '
      '(PGOPTIONS=''-c default_transaction_read_only=on'')' USING ERRCODE = '25006';
  END IF;
  IF nullif(current_setting('request.jwt.claims', true), '') IS NOT NULL THEN
    RAISE EXCEPTION 'relationship reconciliation detector: an end-user JWT is set; run as an operator'
      USING ERRCODE = '42501';
  END IF;
END
$guard$;

WITH
coach_scoped AS (
  SELECT s.id, s.user_id, s.coach_id, s.kind, s.status, s.created_at,
         s.status IN ('active', 'trialing', 'past_due', 'unpaid') AS paying
    FROM public.subscriptions s
   WHERE s.kind IN ('coach', 'package_monthly') AND s.coach_id IS NOT NULL
),
pair_subs AS (
  SELECT user_id, coach_id,
         count(*) FILTER (WHERE paying)                         AS n_paying,
         count(*)                                               AS n_all,
         max(created_at) FILTER (WHERE NOT paying)              AS last_ended_created,
         jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'status', status) ORDER BY created_at) AS subs
    FROM coach_scoped GROUP BY user_id, coach_id
),
rel AS (
  SELECT r.id, r.coach_id, r.client_id, r.status, r.created_at, r.cancelled_at, r.cancelled_by,
         r.invite_id, to_jsonb(r) ->> 'activated_by' AS activated_by
    FROM public.coach_client_relationships r
),
findings AS (
  SELECT 'TWO_LIVE_COACH_SCOPED' AS class, 'high' AS severity, r.id AS relationship_id,
         p.user_id AS client_id, p.coach_id, coalesce(r.status, 'none') AS status,
         jsonb_build_object('paying', p.n_paying, 'subscriptions', p.subs) AS details
    FROM pair_subs p LEFT JOIN rel r ON r.client_id = p.user_id AND r.coach_id = p.coach_id
   WHERE p.n_paying >= 2
  UNION ALL
  SELECT 'ENDED_WITH_LIVE_SUB', 'high', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('paying', p.n_paying, 'subscriptions', p.subs, 'cancelled_at', r.cancelled_at,
                            'cancelled_by', r.cancelled_by)
    FROM rel r JOIN pair_subs p ON p.user_id = r.client_id AND p.coach_id = r.coach_id
   WHERE r.status IN ('cancelled', 'rejected', 'pending') AND p.n_paying > 0
  UNION ALL
  SELECT 'SUSPENDED_WITH_LIVE_SUB', 'medium', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('paying', p.n_paying, 'subscriptions', p.subs)
    FROM rel r JOIN pair_subs p ON p.user_id = r.client_id AND p.coach_id = r.coach_id
   WHERE r.status = 'suspended' AND p.n_paying > 0
  UNION ALL
  SELECT 'LIVE_SUB_NO_RELATIONSHIP', 'high', NULL, p.user_id, p.coach_id, 'none',
         jsonb_build_object('paying', p.n_paying, 'subscriptions', p.subs)
    FROM pair_subs p
   WHERE p.n_paying > 0
     AND NOT EXISTS (SELECT 1 FROM rel r WHERE r.client_id = p.user_id AND r.coach_id = p.coach_id)
  UNION ALL
  SELECT 'ACTIVE_SUB_ENDED', 'medium', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('subscriptions', p.subs, 'activated_by', r.activated_by)
    FROM rel r JOIN pair_subs p ON p.user_id = r.client_id AND p.coach_id = r.coach_id
   WHERE r.status = 'active' AND p.n_paying = 0
     AND NOT EXISTS (SELECT 1 FROM public.payments y
                      WHERE y.user_id = r.client_id AND y.coach_id = r.coach_id
                        AND y.status IN ('paid', 'succeeded', 'completed')
                        AND y.created_at > p.last_ended_created)
  UNION ALL
  SELECT 'ACTIVE_PAID_NO_MONEY', 'medium', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('activated_by', r.activated_by)
    FROM rel r
   WHERE r.status = 'active' AND r.activated_by = 'system'
     AND NOT EXISTS (SELECT 1 FROM coach_scoped s WHERE s.user_id = r.client_id AND s.coach_id = r.coach_id)
     AND NOT EXISTS (SELECT 1 FROM public.payments y
                      WHERE y.user_id = r.client_id AND y.coach_id = r.coach_id
                        AND y.status IN ('paid', 'succeeded', 'completed'))
  UNION ALL
  SELECT 'ACTIVE_WITH_END_RECORD', 'medium', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('cancelled_at', r.cancelled_at, 'cancelled_by', r.cancelled_by)
    FROM rel r WHERE r.status = 'active' AND (r.cancelled_at IS NOT NULL OR r.cancelled_by IS NOT NULL)
  UNION ALL
  SELECT 'CANCELLED_NO_END_TIME', 'medium', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('cancelled_by', r.cancelled_by, 'created_at', r.created_at)
    FROM rel r WHERE r.status = 'cancelled' AND r.cancelled_at IS NULL
  UNION ALL
  SELECT 'SELF_RELATIONSHIP', 'high', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('activated_by', r.activated_by)
    FROM rel r WHERE r.coach_id = r.client_id
  UNION ALL
  SELECT 'COACH_NOT_A_COACH', 'high', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('coach_role', coalesce(u.role, '(no profile)'), 'activated_by', r.activated_by)
    FROM rel r LEFT JOIN public.user_profiles u ON u.id = r.coach_id
   WHERE r.status IN ('active', 'pending', 'suspended') AND coalesce(u.role, '') <> 'coach'
  UNION ALL
  SELECT 'UNKNOWN_STATUS', 'medium', r.id, r.client_id, r.coach_id, r.status, '{}'::jsonb
    FROM rel r WHERE r.status NOT IN ('pending', 'active', 'cancelled', 'rejected', 'suspended')
  UNION ALL
  SELECT 'INVITE_ROW_NOT_ACTIVE', 'low', r.id, r.client_id, r.coach_id, r.status,
         jsonb_build_object('invite_id', r.invite_id, 'invite_status', i.status, 'accepted_at', i.accepted_at,
                            'cancelled_by', r.cancelled_by)
    FROM rel r JOIN public.coach_invites i ON i.id = r.invite_id
   WHERE i.status = 'accepted' AND r.status <> 'active'
  UNION ALL
  SELECT 'CLIENT_MULTI_ACTIVE', 'info', NULL, r.client_id, NULL, 'active',
         jsonb_build_object('active_coaches', count(*))
    FROM rel r WHERE r.status = 'active' GROUP BY r.client_id HAVING count(*) > 1
  UNION ALL
  SELECT 'CREDITS_NO_RELATIONSHIP', 'low', NULL, c.client_id, c.coach_id, 'none',
         jsonb_build_object('credit_rows', count(*),
                            'unused', sum(coalesce(c.sessions_total, 0) - coalesce(c.sessions_used, 0)))
    FROM public.client_session_credits c
   WHERE NOT EXISTS (SELECT 1 FROM rel r WHERE r.client_id = c.client_id AND r.coach_id = c.coach_id)
   GROUP BY c.client_id, c.coach_id
  HAVING sum(coalesce(c.sessions_total, 0) - coalesce(c.sessions_used, 0)) > 0
),
facts AS (
  SELECT 'FACTS' AS class, 'info' AS severity, NULL::uuid AS relationship_id, NULL::uuid AS client_id,
         NULL::uuid AS coach_id, '-' AS status,
         jsonb_build_object(
           'run_at_server', now(), 'db', current_database(), 'db_user', current_user,
           'role_bypasses_rls', (SELECT rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = current_user),
           'has_193_activated_by', EXISTS (SELECT 1 FROM information_schema.columns
                                           WHERE table_schema = 'public' AND table_name = 'coach_client_relationships'
                                             AND column_name = 'activated_by'),
           'has_203_transitions', EXISTS (SELECT 1 FROM pg_trigger
                                          WHERE tgname = 'trg_relationship_transitions' AND tgenabled IN ('O', 'A')),
           'relationships', (SELECT count(*) FROM rel),
           'coach_scoped_subscriptions', (SELECT count(*) FROM coach_scoped),
           'findings', (SELECT count(*) FROM findings)) AS details
)
SELECT class, severity, relationship_id, client_id, coach_id, status, details
  FROM (SELECT *, 0 AS ord FROM facts
        UNION ALL
        SELECT *, CASE severity WHEN 'high' THEN 1 WHEN 'medium' THEN 2 WHEN 'low' THEN 3 ELSE 4 END
          FROM findings) x
 ORDER BY ord, class, client_id, coach_id;
