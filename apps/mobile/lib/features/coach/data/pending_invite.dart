import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/observability/app_failure.dart';

/// What redeeming a remembered invite did.
enum InviteOutcome {
  /// No invite was waiting, or nobody is signed in yet.
  none,

  /// The client is now linked to the coach who invited them.
  linked,

  /// The invite is not valid for this account (expired, already used, sent to
  /// another email). It is not retried for this account; it is kept for the
  /// account it was sent to until used or a week old (DD-F7).
  invalid,

  /// It could not be redeemed right now (network, or the server does not have
  /// the invite function yet). It is kept for the next sign-in.
  notYet,
}

/// A coach's invite, from the link in the invite email
/// (`/#/signup?invite=<token>`) to the moment the client is signed in.
///
/// OWNER DECISION 4, 2026-11-15 (Julia): signing up from the invite link --
/// matching email, unexpired, single use -- creates an active relationship
/// marked coach-invited (0% commission); paid access then follows decision 1.
///
/// Until now nothing read the token: an invite never linked anyone. The token
/// is remembered on the device when the link is opened (sign-up usually needs
/// an email confirmation in between) and redeemed through
/// `accept_coach_invite` (migration 194), which checks everything server-side
/// and tells both parties.
class PendingInvite {
  PendingInvite._();

  static const storageKey = 'pending_coach_invite';

  /// The accounts the server refused the remembered token for (DD-F7).
  static const refusedForKey = 'pending_coach_invite_refused_for';

  /// When the remembered token was captured (DD-F7).
  static const capturedAtKey = 'pending_coach_invite_captured_at';

  /// How long a captured token is kept without a redemption: the invite's own
  /// default lifetime (001: expires_at = now() + 7 days). The server stays the
  /// authority; this only stops a dead token being carried for ever.
  static const keepFor = Duration(days: 7);

  static Future<InviteOutcome>? _inFlight;
  static String? _inFlightFor;

  /// Remembers [token] from an invite link. A blank token is ignored. A new
  /// token starts fresh; the same token opened again keeps what is known.
  static Future<void> capture(String? token) async {
    final t = token?.trim() ?? '';
    if (t.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(storageKey) == t) return;
    await prefs.setString(storageKey, t);
    await prefs.setString(capturedAtKey, DateTime.now().toUtc().toIso8601String());
    await prefs.remove(refusedForKey);
  }

  /// Redeems the remembered invite for the signed-in account. Calls that
  /// overlap FOR THE SAME ACCOUNT share one attempt: an invite is single use, so
  /// a second attempt would report the invite just used as invalid.
  static Future<InviteOutcome> redeem(SupabaseClient db) {
    final uid = db.auth.currentUser?.id;
    if (uid == null) return Future.value(InviteOutcome.none);
    return redeemFor(db, uid);
  }

  /// [redeem] for account [uid] (the signed-in account; separate so the
  /// per-account bookkeeping can be tested without signing in twice).
  @visibleForTesting
  static Future<InviteOutcome> redeemFor(SupabaseClient db, String uid,
      {String? Function()? signedIn}) {
    // DD-F7: an attempt in flight for ANOTHER account is not this account's
    // answer -- it was handed to whoever signed in next, and their own
    // redemption never ran.
    if (_inFlight != null && _inFlightFor == uid) return _inFlight!;
    final attempt = _redeem(db, uid, signedIn ?? () => db.auth.currentUser?.id);
    _inFlight = attempt;
    _inFlightFor = uid;
    return attempt.whenComplete(() {
      if (identical(_inFlight, attempt)) {
        _inFlight = null;
        _inFlightFor = null;
      }
    });
  }

  static Future<void> _forget(SharedPreferences prefs) async {
    await prefs.remove(storageKey);
    await prefs.remove(capturedAtKey);
    await prefs.remove(refusedForKey);
  }

  static Future<InviteOutcome> _redeem(
      SupabaseClient db, String uid, String? Function() signedIn) async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(storageKey);
    if (token == null || token.isEmpty) return InviteOutcome.none;
    final captured = DateTime.tryParse(prefs.getString(capturedAtKey) ?? '');
    if (captured != null && DateTime.now().toUtc().difference(captured) > keepFor) {
      await _forget(prefs);
      return InviteOutcome.none;
    }
    final refusedFor = prefs.getStringList(refusedForKey) ?? const <String>[];
    // Refused for this account already: not retried for ever.
    if (refusedFor.contains(uid)) return InviteOutcome.invalid;
    // Review S2 (2026-12-02): the call runs as whoever is signed in WHEN it is
    // made. Another account by now: not this account's attempt (P0-FL-59c).
    if (signedIn() != uid) return InviteOutcome.notYet;
    try {
      await db.rpc('accept_coach_invite', params: {'p_token': token});
      await _forget(prefs);
      return InviteOutcome.linked;
    } on PostgrestException catch (e) {
      // 42501 is the server's one answer for "not valid for you". It cannot say
      // whether the invite is dead or simply not THIS account's (DD-F7: another
      // account signing in on the device first erased the invitee's token), so
      // the refusal is remembered for this account and the token is kept for
      // the account it was sent to -- until it is used or [keepFor] passes.
      if (e.code == '42501') {
        // A switch during the call: the refusal may be the NEW account's, so it
        // is recorded for nobody (the next sign-in asks again).
        if (signedIn() != uid) return InviteOutcome.notYet;
        await prefs.setStringList(refusedForKey, [...refusedFor, uid]);
        reportError('PendingInvite.redeem.invalid', e);
        return InviteOutcome.invalid;
      }
      reportError('PendingInvite.redeem', e);
      return InviteOutcome.notYet;
    } catch (e) {
      reportError('PendingInvite.redeem', e);
      return InviteOutcome.notYet;
    }
  }
}
