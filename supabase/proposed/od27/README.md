# OD-27 drafts: two live coach-scoped subscriptions for one client/coach pair (NOT wired in, NOT approved)

**The defect (review A A-9 / payment review H P3-8), reproduced.** `create-checkout`'s K-08 refuses a second
live subscription of the SAME product (`coach` vs `coach`), not a `package_monthly` (a coach's monthly or hybrid
service) next to a `coach` subscription to the same coach, in either order. The webhook's
`customer.subscription.deleted` branch (`stripe-webhook/index.ts:144-163`) ends the coaching relationship when
ANY coach-scoped subscription ends. So a client paying twice loses coaching when one of the two ends, while
the other keeps billing. `coach_scoped_subscriptions.test.mjs` "REPRO" drives a line-for-line transcription
of that branch (`todayEndOnDeleted`) and shows it. Detecting existing pairs on QA: class `TWO_LIVE_COACH_SCOPED`
in `supabase/scripts/relationship_reconciliation_detect_readonly.sql`.

| Variant | What changes | Where it would go | Consequence |
|---|---|---|---|
| **A** keep while another pays (review A's proposed default) | `deleted` ends the relationship only when no other `coach`/`package_monthly` subscription for the pair is `active`/`trialing`/`past_due`/`unpaid`; a failed read answers 500 (Stripe retries) | replace index.ts:150-152's condition with `variantA_endOnDeleted` | The client keeps coaching while still paying; double billing continues until ops/client cancel one |
| **B** refuse the second one at checkout | `create-checkout` refuses (409 `already_subscribed`) any coach-scoped purchase while a live coach-scoped subscription to the same coach exists | call `variantB_checkoutConflict` in the K-08 block, with `kind` = `package_monthly` for a recurring package | No new double subscriptions; existing pairs still need A or ops; a client cannot hold "coaching + a monthly service" from one coach at all (product choice) |
| **C** supersede the older one | when a coach-scoped subscription becomes live, every older live one for the pair is set `cancel_at_period_end` at Stripe (no refund, no proration) | the checkout fulfilment for `coach`/`package_monthly`, plus A's end gate | One subscription per pair after a period; needs A as well or the older one's end still ends coaching; refund/proration stays an owner payment decision |

Run: `node --test supabase/proposed/od27/coach_scoped_subscriptions.test.mjs` (14 tests; mutation: 8/8 killed,
log in the WS3 report). Not run by CI (outside `supabase/tests/functions/`), on purpose: nothing here is approved.
