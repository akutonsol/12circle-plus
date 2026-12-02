// DD-B5e (deep-dive 2026-12-02) — who send-invite-email will mail, and what it
// may put in the HTML.
//
// THE DEFECTS
//   * The function checked only that the caller was signed in, then mailed ANY
//     address it was given, as "<caller's name> invited you to train on 12 Circle",
//     with the caller's email as reply-to. Any client could send platform-branded
//     invite email to anyone (spam / phishing), with a join link carrying any
//     token. (The link's server half, accept_coach_invite, is B5 — PROV-194-INVITER.)
//   * The caller's own first_name/last_name went into the HTML unescaped:
//     HTML injection in a platform email.
//
// THE RULE — mail only an invite that already exists, written by the caller:
//   * the caller is a coach or an admin (user_profiles.role);
//   * client invite: a PENDING coach_invites row with coach_id = caller,
//     invitee_email = the address (case-insensitive) and token = the token sent;
//   * team invite: an UNACCEPTED coach_team_invites row with coach_id = caller and
//     email = the address (case-insensitive).
// Both app call sites insert that row first (coach_relationship_service.dart
// sendInvite; coach_business_screen.dart _showInviteTeam), so nothing the app
// does is refused.
//
// Plain JS (no Deno APIs): runs under Deno in the function and under
// `node --test` (supabase/tests/functions/invite_gate.test.mjs).

const INVITER_ROLES = new Set(['coach', 'admin']);

/** Escapes text for an HTML text node or a double-quoted attribute. */
export function escapeHtml(value) {
  return String(value ?? '')
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
}

/**
 * Text for an email header (the subject): control characters (CR/LF included)
 * become spaces, runs of whitespace collapse, and it is capped at 80 characters.
 * Security run 2026-12-02: the caller's own profile name went into the subject raw.
 */
export function headerText(value) {
  // eslint-disable-next-line no-control-regex
  const flat = String(value ?? '').replace(/[\u0000-\u001f\u007f]/g, ' ').replace(/\s+/g, ' ').trim();
  return flat.length > 80 ? flat.slice(0, 80) : flat;
}

/**
 * @param {object} a
 * @param {string|null|undefined} a.role       the caller's user_profiles.role
 * @param {'client'|'team'|string} a.type
 * @param {string|undefined} a.email
 * @param {string|undefined} a.token
 * @param {() => Promise<boolean>} a.clientInviteExists  pending coach_invites row (caller, email, token)
 * @param {() => Promise<boolean>} a.teamInviteExists    unaccepted coach_team_invites row (caller, email)
 * @returns {Promise<{ok: true} | {ok: false, status: number, error: string}>}
 */
export async function authorizeInvite({ role, type, email, token, clientInviteExists, teamInviteExists }) {
  if (!email || typeof email !== 'string') return { ok: false, status: 400, error: 'email required' };
  // One refusal for every "not yours to send" reason: no oracle on which invites exist.
  const refused = { ok: false, status: 403, error: 'invite not found' };
  if (!INVITER_ROLES.has(role ?? '')) return refused;
  if (type === 'team') {
    return (await teamInviteExists()) ? { ok: true } : refused;
  }
  if (type === 'client') {
    if (!token || typeof token !== 'string') return refused;
    return (await clientInviteExists()) ? { ok: true } : refused;
  }
  return { ok: false, status: 400, error: 'unknown invite type' };
}
