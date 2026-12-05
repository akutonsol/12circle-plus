// Creates a Stripe Checkout Session for one of the three 12 Circle flows:
//   kind = 'coach'        → client subscribes to a coach (recurring, price from coach.pricing_monthly)
//   kind = 'coach_plan'   → COACH pays platform plan (recurring, tier starter|growth|elite)
//   kind = 'self_guided'  → Self-Guided membership $29/mo (recurring, STRIPE_SELF_GUIDED_PRICE_ID)
//   kind = 'ai_guided'    → AI-Guided membership   $59/mo (recurring, STRIPE_AI_GUIDED_PRICE_ID)
//   kind = 'event_ticket' → buy an event ticket (one-time, price from event.price)
// Runs in test mode until live keys are set. Secret key never leaves the server.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import Stripe from 'https://esm.sh/stripe@16.12.0?target=deno';
import { allowedOrigins, primaryOrigin, safeRedirect } from '../redirect_guard.mjs';
import { eventCapacityRefusal } from './event_capacity.mjs';

const STRIPE_SECRET_KEY = Deno.env.get('STRIPE_SECRET_KEY') ?? '';
const MEMBERSHIP_PRICE_IDS: Record<string, string> = {
  self_guided: Deno.env.get('STRIPE_SELF_GUIDED_PRICE_ID') ?? '',
  ai_guided: Deno.env.get('STRIPE_AI_GUIDED_PRICE_ID') ?? '',
};
const COACH_PLAN_PRICE_IDS: Record<string, string> = {
  starter: Deno.env.get('STRIPE_COACH_STARTER_PRICE_ID') ?? '',
  growth: Deno.env.get('STRIPE_COACH_GROWTH_PRICE_ID') ?? '',
  elite: Deno.env.get('STRIPE_COACH_ELITE_PRICE_ID') ?? '',
};
const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? '';
const SUPABASE_SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const SUPABASE_ANON_KEY = Deno.env.get('SUPABASE_ANON_KEY') ?? '';
// R2-7: client-suggested return URLs are used only on an approved origin (redirect_guard.mjs).
const REDIRECT_ORIGINS = allowedOrigins({
  appUrl: Deno.env.get('APP_URL'),
  extra: Deno.env.get('CHECKOUT_REDIRECT_ORIGINS'),
  live: (Deno.env.get('STRIPE_SECRET_KEY') ?? '').startsWith('sk_live_'),
  onReject: (entry: string) => console.warn('redirect allow-list: ignored configuration entry', JSON.stringify(entry)),
});
const APP_ORIGIN = primaryOrigin(REDIRECT_ORIGINS);   // W1-11: server defaults follow APP_URL

const stripe = new Stripe(STRIPE_SECRET_KEY, {
  apiVersion: '2024-06-20',
  httpClient: Stripe.createFetchHttpClient(),
});

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-app-build',
};
const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  try {
    const authHeader = req.headers.get('Authorization') ?? '';
    const userDb = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
      global: { headers: { Authorization: authHeader } },
    });
    const { data: { user } } = await userDb.auth.getUser();
    if (!user) return json({ error: 'Unauthorized' }, 401);

    const { kind, coachId, eventId, packageId, tier, successUrl, cancelUrl, embedded, returnUrl } =
      await req.json() as {
        kind: 'coach' | 'coach_plan' | 'self_guided' | 'ai_guided' | 'event_ticket' | 'package';
        coachId?: string;
        eventId?: string;
        packageId?: string;
        tier?: 'starter' | 'growth' | 'elite';
        successUrl?: string;
        cancelUrl?: string;
        embedded?: boolean;     // true → Stripe Embedded Checkout (returns client_secret)
        returnUrl?: string;     // embedded completion redirect
      };

    const db = createClient(SUPABASE_URL, SUPABASE_SERVICE_KEY);

    // K-08 · a second live subscription for what the user already pays for is a
    // double charge: nothing here checked, and every call minted another Stripe
    // subscription. Refuse BEFORE any Stripe call (no customer, no session).
    //   membership  -> any live self/AI membership: change it in place
    //                  (update-subscription), never buy a second one;
    //   coach_plan  -> any live coach plan: two plans bill twice and the later
    //                  webhook overwrites max_clients;
    //   coach       -> a live subscription to THIS coach.
    // Recurring packages are not checked: the subscription row does not record
    // which package it is, and whether two packages from one coach may run at
    // once is an open owner decision.
    const LIVE = ['active', 'trialing', 'past_due', 'incomplete', 'unpaid'];
    const sameProduct: Record<string, string[]> = {
      self_guided: ['self_guided', 'ai_guided'],
      ai_guided: ['self_guided', 'ai_guided'],
      coach_plan: ['coach_plan'],
      coach: ['coach'],
    };
    // WP3-A16: own keys only -- '__proto__' / 'constructor' must not resolve to Object.prototype.
    if (Object.hasOwn(sameProduct, kind)) {
      if (kind === 'coach' && !coachId) return json({ error: 'coachId required' }, 400);
      let existingQuery = db
        .from('subscriptions')
        .select('id, kind, status')
        .eq('user_id', user.id)
        .in('kind', sameProduct[kind])
        .in('status', LIVE);
      if (kind === 'coach') existingQuery = existingQuery.eq('coach_id', coachId!);
      const { data: existing, error: existingError } = await existingQuery.limit(1).maybeSingle();
      if (existingError) {
        // Unknown is not "none": a failed check must not become a second charge.
        return json({ error: 'Could not check your current subscriptions. Try again.' }, 503);
      }
      if (existing) {
        return json({
          error: kind === 'coach_plan'
            ? 'You already have a coach plan. Change or cancel it from Billing first.'
            : kind === 'coach'
              ? 'You already subscribe to this coach.'
              : 'You already have a membership. Change your plan instead of buying a second one.',
          code: 'already_subscribed',
          subscriptionId: existing.id,
          existingKind: existing.kind,
          existingStatus: existing.status,
        }, 409);
      }
      // The same check for a purchase whose payment is still clearing. Since the payment-integrity
      // pass (migration 208) a session that completes 'unpaid' (ACH, SEPA, ...) writes no
      // subscription row until Stripe confirms the money, so the query above cannot see it; the
      // checkout ledger can. Without this a client could buy the same thing twice while the first
      // debit is processing. Bounded at 30 days so a lost async event cannot block a re-purchase
      // forever (the stale row stays visible to ops in the ledger).
      let waitingQuery = db
        .from('stripe_checkout_ledger')
        .select('checkout_session_id')
        .eq('user_id', user.id)
        .in('kind', sameProduct[kind])
        .eq('state', 'awaiting_payment')
        .gt('created_at', new Date(Date.now() - 30 * 24 * 3600 * 1000).toISOString());
      if (kind === 'coach') waitingQuery = waitingQuery.eq('coach_id', coachId!);
      const { data: waiting, error: waitingError } = await waitingQuery.limit(1).maybeSingle();
      if (waitingError) {
        return json({ error: 'Could not check your current subscriptions. Try again.' }, 503);
      }
      if (waiting) {
        return json({
          error: 'A payment for this is still being processed. You will get access as soon as it clears.',
          // The app shows the message of an 'already_subscribed' refusal (payment_service.dart
          // checkoutRefusal); this IS one -- the purchase exists, its money has not cleared.
          code: 'already_subscribed',
          paymentProcessing: true,
        }, 409);
      }
    }

    // ── What may not be bought at all, refused before any Stripe call or payment row ──
    // R2-F10 (payment review 2): a coach does not buy its own coaching.
    if (kind === 'coach' && coachId === user.id) return json({ error: 'You cannot subscribe to your own coaching.' }, 400);
    if (kind === 'package') {
      if (!packageId) return json({ error: 'packageId required' }, 400);
      // R2-F3: only an ACTIVE package is for sale (a withdrawn one was still sold).
      const { data: offered, error: offeredError } = await db
        .from('coach_packages')
        .select('coach_id')
        .eq('id', packageId)
        .eq('active', true)
        .maybeSingle();
      if (offeredError) return json({ error: 'Could not start checkout. Try again.' }, 503);
      if (!offered) return json({ error: 'Package not found' }, 404);
      if (offered.coach_id === user.id) return json({ error: 'You cannot buy your own package.' }, 400);
    }
    // R5-F2 (integration review 5): an event ticket is not sold twice -- not when the member
    // already holds a paid registration, and not while a delayed payment for this event is still
    // clearing (the ledger row is awaiting_payment; it has no event_id, so it is found through its
    // payment row). Without this the app's own guard (a registration exists) let a second ticket
    // be bought while the first debit was processing.
    if (kind === 'event_ticket' && eventId) {
      const { data: held, error: heldError } = await db
        .from('event_registrations')
        .select('id')
        .eq('event_id', eventId)
        .eq('user_id', user.id)
        .eq('paid', true)
        .limit(1)
        .maybeSingle();
      if (heldError) return json({ error: 'Could not check your tickets. Try again.' }, 503);
      if (held) {
        return json({
          error: 'You already have a ticket for this event.',
          code: 'already_subscribed',
        }, 409);
      }
      const { data: clearing, error: clearingError } = await db
        .from('stripe_checkout_ledger')
        .select('checkout_session_id, payments!inner(event_id)')
        .eq('user_id', user.id)
        .eq('kind', 'event_ticket')
        .eq('state', 'awaiting_payment')
        .eq('payments.event_id', eventId)
        .gt('created_at', new Date(Date.now() - 30 * 24 * 3600 * 1000).toISOString())
        .limit(1)
        .maybeSingle();
      if (clearingError) return json({ error: 'Could not check your tickets. Try again.' }, 503);
      if (clearing) {
        return json({
          error: 'A payment for this ticket is still being processed. You will get it as soon as it clears.',
          code: 'already_subscribed',
          paymentProcessing: true,
        }, 409);
      }
    }

    // Reuse or create the Stripe customer for this user.
    const { data: profile } = await db
      .from('user_profiles')
      .select('stripe_customer_id, email, first_name, last_name')
      .eq('id', user.id)
      .maybeSingle();

    let customerId = profile?.stripe_customer_id as string | null;
    if (!customerId) {
      const customer = await stripe.customers.create({
        email: profile?.email ?? user.email ?? undefined,
        name: [profile?.first_name, profile?.last_name].filter(Boolean).join(' ') || undefined,
        metadata: { supabase_user_id: user.id },
      });
      customerId = customer.id;
      await db.from('user_profiles').update({ stripe_customer_id: customerId }).eq('id', user.id);
    }

    const success = safeRedirect(successUrl, `${APP_ORIGIN}/payment-success`, REDIRECT_ORIGINS);
    const cancel = safeRedirect(cancelUrl, `${APP_ORIGIN}/payment-cancel`, REDIRECT_ORIGINS);

    // ── Build the per-kind session parameters (mode, line items, metadata) ──
    let mode: 'subscription' | 'payment';
    // deno-lint-ignore no-explicit-any
    let lineItems: any[];
    let metadata: Record<string, string>;
    let pendingPaymentId: string | null = null;
    let coachingAmountCents = 0; // > 0 → route via the coach's Connect account

    if (kind === 'coach') {
      if (!coachId) return json({ error: 'coachId required' }, 400);
      const { data: coach } = await db
        .from('user_profiles')
        .select('pricing_monthly, first_name, last_name')
        .eq('id', coachId)
        .maybeSingle();
      // A per-client custom price on the relationship overrides the global price.
      const { data: rel } = await db
        .from('coach_client_relationships')
        .select('monthly_price')
        .eq('client_id', user.id)
        .eq('coach_id', coachId)
        .maybeSingle();
      const monthly = Number(rel?.monthly_price ?? coach?.pricing_monthly ?? 0);
      if (!monthly || monthly <= 0) return json({ error: 'Coach has no price set' }, 400);
      coachingAmountCents = Math.round(monthly * 100);
      // WP3-A13: a price that rounds to 0 cents would open a $0 subscription on the PLATFORM
      // account (the Connect block below needs coachingAmountCents > 0) and still be fulfilled.
      if (coachingAmountCents <= 0) return json({ error: 'Coach has no price set' }, 400);
      mode = 'subscription';
      lineItems = [{
        quantity: 1,
        price_data: {
          currency: 'usd',
          unit_amount: Math.round(monthly * 100),
          recurring: { interval: 'month' },
          product_data: {
            name: `Coaching — ${[coach?.first_name, coach?.last_name].filter(Boolean).join(' ') || 'Coach'}`,
          },
        },
      }];
      metadata = { kind: 'coach', user_id: user.id, coach_id: coachId };
    } else if (kind === 'coach_plan') {
      if (!tier) return json({ error: 'tier required (starter|growth|elite)' }, 400);
      const priceId = Object.hasOwn(COACH_PLAN_PRICE_IDS, tier) ? COACH_PLAN_PRICE_IDS[tier] : undefined;
      if (!priceId) return json({ error: `Price ID for ${tier} plan not configured` }, 500);
      mode = 'subscription';
      lineItems = [{ price: priceId, quantity: 1 }];
      metadata = { kind: 'coach_plan', user_id: user.id, plan_tier: tier };
    } else if (kind === 'self_guided' || kind === 'ai_guided') {
      const priceId = Object.hasOwn(MEMBERSHIP_PRICE_IDS, kind) ? MEMBERSHIP_PRICE_IDS[kind] : undefined;
      if (!priceId) return json({ error: `Price ID for ${kind} membership not configured` }, 500);
      mode = 'subscription';
      lineItems = [{ price: priceId, quantity: 1 }];
      metadata = { kind, user_id: user.id };
    } else if (kind === 'event_ticket') {
      if (!eventId) return json({ error: 'eventId required' }, 400);
      const { data: ev } = await db
        .from('events')
        .select('title, price, is_free')
        .eq('id', eventId)
        .maybeSingle();
      if (!ev) return json({ error: 'Event not found' }, 404);
      // WP3-A14: a NULL is_free is FREE to the app and to migration 214's registration gate, so it
      // must not be charged here either (only an explicit false is a paid event).
      if (ev.is_free !== false) return json({ error: 'Event is free — no payment needed' }, 400);
      const cents = Math.round(Number(ev.price ?? 0) * 100);
      if (cents <= 0) return json({ error: 'Event has no price' }, 400);
      // R3-10 (migration 222): no ticket checkout for an event whose seats are all held.
      const full = await eventCapacityRefusal(db, eventId);
      if (full) return json(full.body, full.status);
      const { data: pay, error: payError } = await db.from('payments').insert({
        user_id: user.id,
        kind: 'event_ticket',
        event_id: eventId,
        amount_cents: cents,
        currency: 'usd',
        status: 'pending',
      }).select('id').single();
      // No pending payment row -> no checkout. The webhook marks THIS row paid and keys the
      // grant on its id; a session opened without one could be paid and never reconciled.
      if (payError || !pay?.id) return json({ error: 'Could not start checkout. Try again.' }, 503);
      pendingPaymentId = pay.id;
      mode = 'payment';
      lineItems = [{
        quantity: 1,
        price_data: {
          currency: 'usd',
          unit_amount: cents,
          product_data: { name: `Ticket — ${ev.title ?? 'Event'}` },
        },
      }];
      metadata = { kind: 'event_ticket', user_id: user.id, event_id: eventId, payment_id: pendingPaymentId ?? '' };
    } else if (kind === 'package') {
      // A client buys one of a coach's services. single session / package /
      // consultation → one-time payment; monthly & hybrid memberships →
      // recurring subscription. Price comes from the service row.
      if (!packageId) return json({ error: 'packageId required' }, 400);
      const { data: pkg } = await db
        .from('coach_packages')
        .select('id, coach_id, type, name, sessions, price')
        .eq('id', packageId)
        .eq('active', true)
        .maybeSingle();
      if (!pkg) return json({ error: 'Package not found' }, 404);
      const cents = Math.round(Number(pkg.price ?? 0) * 100);
      if (cents <= 0) return json({ error: 'Package has no price' }, 400);
      coachingAmountCents = cents;
      const pkgCoachId = pkg.coach_id as string;
      const sessions = Number(pkg.sessions ?? 0);
      const recurring = pkg.type === 'monthly' || pkg.type === 'hybrid';
      const sessionSuffix = pkg.type === 'bulk'
        ? ` (${sessions} sessions)`
        : pkg.type === 'hybrid' && sessions > 0
          ? ` (${sessions} sessions/mo)`
          : '';
      const label = `${pkg.name ?? 'Coaching package'}${sessionSuffix}`;

      if (recurring) {
        mode = 'subscription';
        lineItems = [{
          quantity: 1,
          price_data: {
            currency: 'usd',
            unit_amount: cents,
            recurring: { interval: 'month' },
            product_data: { name: label },
          },
        }];
        metadata = {
          kind: 'package_monthly', user_id: user.id, coach_id: pkgCoachId, package_id: packageId,
        };
      } else {
        // single session / package / consultation → one-time. Record a pending
        // payment to reconcile.
        const { data: pay, error: payError } = await db.from('payments').insert({
          user_id: user.id,
          kind: 'package',
          coach_id: pkgCoachId,
          package_id: packageId,
          sessions,
          amount_cents: cents,
          currency: 'usd',
          status: 'pending',
        }).select('id').single();
        // No pending payment row -> no checkout: the webhook keys the session-credit grant on
        // this id (client_session_credits.payment_id, unique), and without it a redelivered
        // event could not be told apart from a new purchase (payment integrity 2026-12-03).
        if (payError || !pay?.id) return json({ error: 'Could not start checkout. Try again.' }, 503);
        pendingPaymentId = pay.id;
        mode = 'payment';
        lineItems = [{
          quantity: 1,
          price_data: { currency: 'usd', unit_amount: cents, product_data: { name: label } },
        }];
        metadata = {
          kind: 'package', user_id: user.id, coach_id: pkgCoachId, package_id: packageId,
          payment_id: pendingPaymentId ?? '', sessions: String(sessions),
        };
      }
    } else {
      return json({ error: 'Unknown kind' }, 400);
    }

    // ── Stripe Connect: coaching revenue is charged to the COACH's connected
    // account; 12 Circle takes only a commission (application fee). Platform
    // memberships (self/ai/coach_plan) and event tickets stay on the platform
    // account. coach_invited clients = 0% commission; marketplace = coach rate.
    // deno-lint-ignore no-explicit-any
    const connect: any = {};
    if (coachingAmountCents > 0 && metadata.coach_id) {
      const cId = metadata.coach_id;
      const { data: cAcct } = await db
        .from('user_profiles')
        .select('stripe_account_id, stripe_charges_enabled, marketplace_commission_rate')
        .eq('id', cId)
        .maybeSingle();
      const acct = cAcct?.stripe_account_id as string | null;
      if (!acct || !cAcct?.stripe_charges_enabled) {
        return json({ error: 'This coach has not finished setting up payments yet.' }, 409);
      }
      const { data: rel } = await db
        .from('coach_client_relationships')
        .select('client_source')
        .eq('client_id', user.id)
        .eq('coach_id', cId)
        .maybeSingle();
      const source = (rel?.client_source as string) ?? 'marketplace';
      // Admin-configurable global marketplace commission (platform_settings),
      // falling back to the coach's column then 10%.
      // WP3-A12: a rate is used only when it is a number in [0, 1] (a negative one silently dropped
      // the fee; one above 1 broke every coaching checkout). Migration 246 also refuses such a
      // stored setting (NOT VALID CHECK); an out-of-range value falls back to 10%.
      // RR4-7: exactly the shapes the CHECK accepts (a number, or a plain decimal string), so ' ', '0x1', '1e-1' are not rates.
      const validRate = (v: unknown) => (typeof v === 'number' || (typeof v === 'string' && /^[0-9]+(\.[0-9]+)?$/.test(v))) && Number(v) >= 0 && Number(v) <= 1;
      let marketRate = validRate(cAcct?.marketplace_commission_rate) ? Number(cAcct?.marketplace_commission_rate) : 0.10;
      const { data: setting } = await db.from('platform_settings')
        .select('value').eq('key', 'marketplace_commission_rate').maybeSingle();
      if (setting && validRate(setting.value)) marketRate = Number(setting.value);
      const rate = source === 'coach_invited' ? 0 : marketRate;
      const feeCents = Math.round(coachingAmountCents * rate);
      metadata = {
        ...metadata,
        client_source: source,
        commission_rate: String(rate),
        platform_fee: String(feeCents),
        coach_payout: String(coachingAmountCents - feeCents),
        stripe_account_id: acct,
        service_id: metadata.package_id ?? '',
      };
      if (mode === 'payment') {
        connect.payment_intent_data = {
          transfer_data: { destination: acct },
          ...(feeCents > 0 ? { application_fee_amount: feeCents } : {}),
        };
      } else {
        connect.subscription_data = {
          transfer_data: { destination: acct },
          // WP3-A12: Stripe takes two decimals; Math.round(rate*100) charged 13% for a configured
          // 12.5% while the metadata and ledger recorded 12.5%.
          ...(rate > 0 ? { application_fee_percent: Math.round(rate * 10000) / 100 } : {}),
        };
      }
      // Record the split on the pending payment row (one-time packages).
      // Checked (core follow-ups 2026-12-03, PAY-N4's class): no session exists yet, so a failed
      // write stops here instead of opening a payment whose split is not on record.
      if (pendingPaymentId) {
        const { error: splitError } = await db.from('payments').update({
          client_source: source, commission_rate: rate,
          platform_fee: feeCents, coach_payout: coachingAmountCents - feeCents,
          stripe_account_id: acct, service_id: metadata.package_id || null,
        }).eq('id', pendingPaymentId);
        if (splitError) return json({ error: 'Could not start checkout. Try again.' }, 503);
      }
    }

    // ── Create the session in embedded or redirect mode ──
    // deno-lint-ignore no-explicit-any
    const base: any = { mode, customer: customerId, line_items: lineItems, metadata, ...connect };
    if (embedded) {
      base.ui_mode = 'embedded';
      // Embedded checkout redirects here on completion (with the session id).
      const ret = safeRedirect(returnUrl, success, REDIRECT_ORIGINS);
      base.return_url = ret.includes('{CHECKOUT_SESSION_ID}')
        ? ret
        : `${ret}${ret.includes('?') ? '&' : '?'}session_id={CHECKOUT_SESSION_ID}`;
    } else {
      base.success_url = success;
      base.cancel_url = cancel;
    }

    const session = await stripe.checkout.sessions.create(base);

    // PAY-N4 (core follow-ups 2026-12-03): this write was awaited and its {error} ignored, so a
    // payment row could lose the link to the session that pays it. Checked now: on failure the
    // session -- never handed to the client -- is expired at Stripe (best effort) and the client is
    // told to retry, exactly as a failed pending-payment insert is answered above.
    if (pendingPaymentId) {
      const { error: sessionIdError } = await db.from('payments')
        .update({ stripe_checkout_session_id: session.id })
        .eq('id', pendingPaymentId);
      if (sessionIdError) {
        console.error('create-checkout: storing the session id failed:', sessionIdError.message ?? sessionIdError);
        try {
          await stripe.checkout.sessions.expire(session.id);
        } catch (e) {
          console.error('create-checkout: expiring the unlinked session failed:', e);
        }
        return json({ error: 'Could not start checkout. Try again.' }, 503);
      }
    }

    return embedded
      ? json({ clientSecret: session.client_secret, sessionId: session.id })
      : json({ url: session.url, sessionId: session.id });
  } catch (e) {
    console.error('create-checkout error:', e);
    // WP3-A16: the detail stays in the function log; the caller gets a generic message.
    return json({ error: 'Checkout could not be started. Please try again.' }, 500);
  }
});
