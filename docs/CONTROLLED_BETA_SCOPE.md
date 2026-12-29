# Controlled coaching beta — minimum journeys

A controlled beta is **a few invited coaches and their clients**, on QA-grade infrastructure,
with payments either off or in Stripe test mode. It is beta-ready only when every journey
below has **integration evidence** (local replay, live QA suite, or a recorded manual run) and
its authorization rule is enforced in the database, not only in the UI. Status as of
2026-11-16; "PR" = open, unmerged.

> **Status as of 2026-12-27 (candidate 4855354).** The table below is kept as written on
> 2026-11-16; the per-journey candidate status is in the dated table after it. Evidence key:
> `RUN/` = the run directory `cplus-run/`; `JVM` = `RUN/p6/wp5/JOURNEY_VALIDATION_MATRIX.md`.
> - **Two trees.** `origin/main` is `8f2c8a0` (remote-tracking ref, not re-fetched on
>   2026-12-27). The work since then is on the **unmerged** branch `candidate/p6-2026-12-04`,
>   head `4855354`. Nothing in the candidate is on main, on QA or deployed.
> - **Migrations.** The candidate's chain runs `000`–`246` (`supabase/migrations/`, last file
>   `246_wp3_decision_free_hardening.sql`), not 193–198. QA was last recorded on the 192 schema
>   (read-only check R0, 2026-12-07: `RUN/mission20/MISSION20_FINAL_REPORT.md:175`; not re-checked since). The ordered QA window is 193→246 (`RUN/p6/wp5/MIGRATION_DEPLOYMENT_PLAN_193_246.md`);
>   none of 193–246 is applied.
> - **G-1 (P1, open).** An ex-coach's invite revives an ended relationship (WP3-B1;
>   `RUN/p6/P6_FINAL_REPORT.md:290`, JVM J3/J4/J13). The policy approvals (OD-05, OD-17,
>   OD-19, OD-25, OD-91–93) are recorded 2026-12-05 in the run register
>   (`RUN/p6/G1_APPROVAL_RECORDING_REPORT.md`), not in `docs/MASTER_PRODUCT_DECISIONS.md` §2.
>   **Implementation is not authorized**, so the P1 stays open on the candidate.
> - **Hosted CI is not running.** GitHub Actions is billing-locked: every job ends with 0 steps
>   (CI runs 51885216758 and 52025889776; `RUN/mission32/ledger/LEDGER.md:139`,
>   `RUN/mission32/MISSION32_FINAL_REPORT.md:71`). All Mission 32 verification is **local**
>   (isolated copy, fake backends); it is not hosted CI.
> - **Mission 32 commits** `5037ec7`..`4855354` (12 commits on top of `c953e46`, pushed to the
>   candidate branch, unmerged): client-only fixes and tests; no backend, migration or Edge
>   Function change (`RUN/mission32/MISSION32_FINAL_REPORT.md` §1–§2).
> - **CN-3 device drivers (J7–J11)** are **AUTHORED and UNRUN** (`4855354`). Running them on an
>   AVD needs owner authorization (O-CN3-1). CN-1 (`18553f9`) is a two-actor test over a
>   **fake** backend; it is not integration evidence.
> - **Journeys validated on the candidate: 0 of 14** (JVM "Summary"). No QA, device or hosted
>   run was made. J7/J8 "live ✓" below is the I-WRK-01 read-path leg on QA's 192 schema
>   (run 33129000361): stale, skipped while R-CI-01 holds, and **does not cover the candidate**
>   (JVM line 35).

| # | Journey | Screens | Server / API | Tables | Authorization rule (DB) | Integration evidence required | Status |
|---|---|---|---|---|---|---|---|
| 1 | Client signup | `/signup` → confirm email → `/login` | Supabase Auth | `auth.users`, `user_profiles` (trigger) | role defaults to client; no self-escalation (d02) | live: new account → profile row, role client | **gap**: CI uses pre-made fixtures; email provider not configured |
| 2 | Coach signup | `/signup` (coach) → `/coach-dashboard` | Auth + profile | `user_profiles` (role coach) | who may become a coach is server-controlled (d02) | live: coach account reaches dashboard | **gap**: no live leg; coach role assignment path to confirm |
| 3 | Coach invitation | coach dashboard → invite | `send-invite-email` | `coach_invites` | coach manages own invites | live: invite row + email sent (test inbox) | **blocked**: function not deployed; no email provider |
| 4 | Client acceptance | `/signup?invite=` → sign-in | `accept_coach_invite(token)` (194) | `coach_invites`, `coach_client_relationships` | verified email, unexpired, single use; one refusal | replay ✓ (`policy_193_194` 21/21); live after apply | **migration**: 194 pending |
| 5 | Relationship activation | request → coach approves | PostgREST | `coach_client_relationships` | `activated_by` (193): client self-activation = data sharing only | replay ✓; live after apply | **migration**: 193 pending |
| 6 | Program assignment | coach client detail → Assign | `assignProgram` | `workout_program_assignments`, `workout_programs`, `program_workouts` | coach: active relationship (185) + own program (197); client: own programs only (196) | replay ✓ (`assignment_196_replay` 10/10, ownership matrix) | **migration**: 196–197 (PR #161), 185 (gated) |
| 7 | Workout execution | `/train` → `/workout-detail` → `/active-workout` | session store | `workout_sessions`, `workout_set_logs` | own rows only | **live ✓ I-WRK-01** every CI run | form/steps for assigned movements → PR #166 |
| 8 | Workout completion | finish → summary | session store; PR trigger (190) | `workout_sessions`, PRs, `score_events` | own rows; PR from confirmed sets only | **live ✓** (I-WRK-01) | coach view live → PR #163 |
| 9 | Check-in submission | `/checkins` → `/checkin-form` | PostgREST | `weekly_checkins`, `notifications` | own rows | unit ✓; live leg **missing** | **gap**: add a live leg |
| 10 | Coach check-in review | `/coach-checkin-review` | `submitCoachFeedback` | `weekly_checkins` | active coach only (0-row update = refused) | unit ✓; live **missing** | **gap**; resubmission after review = DEC 6 |
| 11 | Client progress visibility | `/progress`, `/workout-history`, `/strength-progression` | PostgREST | sessions, set logs, measurements | own rows; coach reads active clients | unit ✓ (units #157/#158) | manual QA |
| 12 | Relationship termination | Profile → Cancel Coach; Settings | `cancelCoach`, `cancel-subscription` | relationships, `subscriptions` | decision 2: paid coaching ends at period end | unit ✓ (#149); refresh → PR #162 | **blocked** for paid path: functions not deployed |
| 13 | Correct access revocation | paywalled screens | `client_plan()` | relationships, subscriptions | ended coaching → plan drops; server refuses bookings (195), AI (PR #160) | replay ✓ (193/195); node ✓ (#160) | **migration** 193/195 + **deploy** #160 |
| 14 | Account recovery & re-entry | `/forgot-password` → email → `/reset-password` | Auth recovery | `auth.users` | Supabase Auth | live: reset email → new password works | **blocked**: email provider; native deep links absent (web only) |

### Candidate status as of 2026-12-27 (candidate 4855354)

Copied from the "Current status" row of each journey in JVM (dated 2026-12-04; the commits since the JVM
head, Mission 32's included, change client code, tests, dev and build tooling (the protected-path
guard script, `flutter_build.sh`), the Android manifest, setup and status docs and comments, and moved no
journey up a level). "L-integrated" and "L-tested" are
**local** levels; none counts as integration evidence for beta-readiness.

| # | Candidate status | Evidence |
|---|---|---|
| 1 | L-tested only · hosted unvalidated · blocked by configuration (email provider, hosted URL) and the universal ODs | JVM J1 |
| 2 | L-tested only · hosted unvalidated · blocked by OD-05 / OD-40 (PASS criterion undecided) | JVM J2 |
| 3 | L-integrated · hosted unvalidated · blocked by OD-05 / OD-25; the invite surface is the G-1 P1 path | JVM J3 |
| 4 | L-integrated · hosted unvalidated · blocked by OD-05 / OD-25 / OD-19 (G-1 P1 open on the candidate) | JVM J4 |
| 5 | L-integrated · hosted unvalidated · paid path blocked by OD-82 / OD-30 / OD-88; unpaid path by the universal ODs + OD-04 | JVM J5 |
| 6 | L-integrated · hosted unvalidated · blocked by OD-15b (185) | JVM J6 |
| 7 | QA read path on the 192 schema only (stale) · L-integrated · candidate hosted unvalidated · CI leg blocked by OD-15a; CN-3 driver authored, unrun (`4855354`) | JVM J7 |
| 8 | as 7; beta also blocked by OD-22 / OD-80; CN-3 driver authored, unrun (`4855354`) | JVM J8 |
| 9 | L-integrated · hosted unvalidated · universal ODs (reminder part: OD-70); CN-3 driver authored, unrun (`4855354`) | JVM J9 |
| 10 | L-integrated · hosted unvalidated · universal ODs; CN-3 driver authored, unrun (`4855354`) | JVM J10 |
| 11 | L-integrated · hosted unvalidated · universal ODs (coach-read part needs 185 / OD-15b via 231); CN-3 driver authored, unrun (`4855354`) | JVM J11 |
| 12 | L-integrated · hosted unvalidated · blocked by OD-13a + OD-87 / OD-15b | JVM J12 |
| 13 | L-integrated · hosted unvalidated · blocked by OD-05 (G-1 P1) and OD-15b | JVM J13 |
| 14 | L-tested only · hosted unvalidated · blocked by OD-13d + configuration | JVM J14 |

Validated on the candidate: **0 / 14** (JVM "Summary").

OD-05, OD-17, OD-19, OD-25 and OD-91–93, named as blockers in rows 2–4 and 13, were approved on
2026-12-05 in the run register (`RUN/p6/G1_APPROVAL_RECORDING_REPORT.md`), not in
`docs/MASTER_PRODUCT_DECISIONS.md` §2, and their implementation is not authorized; they still block.

**Update 2026-12-28 (candidate `4128c3c`).** Mission 33 added 10 commits `a69ef73`..`4128c3c` on
`4855354` (client fixes, tests and these status docs; no backend, migration or Edge Function
change), pushed to the candidate branch, unmerged. Verification is local only (full suite 0 failed
in three time zones; `RUN/autonomous-48h/FINAL_REPORT.md` §5; static guards 12 of 13, guard 07 still
fails on the open SEC-R3 item). No journey moved: still **0 / 14**.

## Essential for the controlled beta

Journeys 1–14 above; coach dashboard and client Home; in-app notifications; messaging between a
coach and their clients (enforcement scope = DEC 2); booking a call with the coach (195).

## Later, for public launch

Payments live (Stripe production), marketplace and coach discovery, public leaderboards and
challenges with prizes (needs server-side scoring), AI coaching at scale (cost caps, PD-A13/14),
classes and events, vendor portal, push notifications, native app-store distribution, full
exercise media, women's-health module (out of this programme's scope).

## What "beta-ready" requires (none is met yet)

1. Journeys 1–14 each have integration evidence (live leg or recorded manual run).
2. Migrations 193–198 applied to QA, with the live suites green after.
   [2026-12-27: on the candidate (`4855354`) the set is **193–246**, applied in the ordered
   window of `RUN/p6/wp5/MIGRATION_DEPLOYMENT_PLAN_193_246.md`; none is applied; the live
   suites cannot run in hosted CI while GitHub Actions is billing-locked (CI run 52025889776,
   0 steps); a local run against QA needs owner authorization.
   Not met.]
3. Edge Functions deployed from `main`; email provider and `APP_URL` set; vault set.
4. Julia's week-1 walkthrough recorded.
