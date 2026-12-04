// R2-7 (payment review R2; Phase 6 WP1): server-side validation of every return / redirect URL a
// client may suggest to a payment flow (create-checkout success/cancel/embedded return,
// create-portal-session, stripe-connect onboarding). A suggested URL is used ONLY when it is on an
// approved origin; anything else is ignored and the function's own server default is used -- the
// member still completes the payment and lands on this app's domain, never on someone else's.
//
// Approved origins are CONFIGURATION, not a policy chosen here:
//   APP_URL                    the deployment's app URL (its origin is approved); unset or not
//                              https -> https://12circle.app, the default these functions already use
//   CHECKOUT_REDIRECT_ORIGINS  optional, comma-separated extra origins (e.g. the hosted Flutter web
//                              origin, or http://localhost:<port> for local development). An entry
//                              that is not a bare origin is ignored.
// Native mobile sends no URL and gets the server default, exactly as before.
//
// The check is deliberately literal: the RAW string must start with an approved origin followed by
// '/', '?' or '#' (or be the origin itself), contain only printable ASCII without '\', and parse to
// that same origin with no credentials. Nothing is normalised (an upper-case or trailing-dot host is
// refused, not repaired), so there is no parser differential between this check, Stripe and a
// browser. `{CHECKOUT_SESSION_ID}` survives because the accepted string is returned unchanged.
//
// Plain JavaScript so Node's test runner exercises it unchanged:
// supabase/tests/functions/payment_redirect_r2_7.test.mjs.

export const DEFAULT_APP_ORIGIN = 'https://12circle.app';
const MAX_LEN = 2048;

function bareOrigin(value, { allowLoopbackHttp }) {
  if (typeof value !== 'string') return null;
  const v = value.trim();
  if (!v) return null;
  let u;
  try { u = new URL(v); } catch { return null; }
  if (u.username || u.password) return null;
  const loopback = u.hostname === 'localhost' || u.hostname === '127.0.0.1';
  if (u.protocol !== 'https:' && !(allowLoopbackHttp && loopback && u.protocol === 'http:')) return null;
  return u.origin;
}

/**
 * The approved origins: APP_URL's origin (or the default) FIRST, then CHECKOUT_REDIRECT_ORIGINS
 * entries. `live` (the deployment uses a live Stripe key) refuses plain-http loopback entries.
 * `onReject(entry)` is told about every configuration entry that is not used (WP1 review W1-10), so
 * an operator who mistyped an origin finds out at cold start instead of from a member.
 */
export function allowedOrigins({ appUrl, extra, live = false, onReject = null } = {}) {
  const app = bareOrigin(appUrl, { allowLoopbackHttp: false });
  if (appUrl && !app && onReject) onReject(String(appUrl));
  const out = new Set([app ?? DEFAULT_APP_ORIGIN]);
  for (const part of String(extra ?? '').split(',')) {
    const p = part.trim();
    if (!p) continue;
    const o = bareOrigin(p, { allowLoopbackHttp: !live });
    // only a BARE origin is accepted as configuration (no path, query or fragment)
    if (o && (p === o || p === `${o}/`)) out.add(o);
    else if (onReject) onReject(p);
  }
  return out;
}

/** The deployment's own origin (APP_URL's, or the default): where server defaults point. */
export function primaryOrigin(origins) {
  for (const o of origins) return o;
  return DEFAULT_APP_ORIGIN;
}

/** True when `candidate` may be handed to Stripe as a return URL. */
export function isAllowedRedirect(candidate, origins) {
  if (typeof candidate !== 'string' || candidate.length === 0 || candidate.length > MAX_LEN) return false;
  if (!/^[\x21-\x7e]+$/.test(candidate) || candidate.includes('\\')) return false;
  for (const o of origins) {
    const prefixed = candidate === o || candidate.startsWith(`${o}/`)
      || candidate.startsWith(`${o}?`) || candidate.startsWith(`${o}#`);
    if (!prefixed) continue;
    let u;
    try { u = new URL(candidate); } catch { return false; }
    // W1-10: a path that starts with '//' could become a protocol-relative Location on a host that
    // rewrites it (e.g. a trailing-slash redirect); refused.
    if (u.pathname.startsWith('//')) return false;
    // re-review W2-6: an encoded '/' or '\' in the PATH could be decoded by a host into a '//' and
    // collapsed into a protocol-relative redirect; refused (the query is data and is not checked).
    if (/%2f|%5c/i.test(u.pathname)) return false;
    return u.origin === o && !u.username && !u.password;
  }
  return false;
}

/** `candidate` when approved, otherwise the server's own `fallback`. */
export function safeRedirect(candidate, fallback, origins) {
  return isAllowedRedirect(candidate, origins) ? candidate : fallback;
}
