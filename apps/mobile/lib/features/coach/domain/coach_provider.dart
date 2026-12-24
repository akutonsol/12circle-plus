import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/finite_number.dart';
import '../../auth/domain/auth_provider.dart';
import '../../payments/domain/payment_provider.dart'
    show ownedReadProvider, paymentAccountProvider;
import '../data/coach_relationship_service.dart';

final _db = Supabase.instance.client;
final _relSvc = CoachRelationshipService();

// ── Active coach for the current client (returns null if only pending) ────────
//
// A failed read throws. It used to return null, which is "no coach": F-15's
// /profile branch for a failure could never be reached, and a client whose read
// failed was told "No coach assigned yet — Complete onboarding to choose your
// coach." Every reader handles the error (`coachSectionFor`, `coachAddressed`,
// `checkinSubmitLabel`) or reads `valueOrNull`, which is null as before.
//
// P0-RM-1 (C14-62b-03) · read for the member by id only, and only theirs is
// held. It watched the whole User: a token refresh (a new User, the same
// member) re-read it, and on a change of account Riverpod held the last
// member's coach through the next one's read — every `valueOrNull` reader drew
// A's coach (name, avatar, Cancel) to B until B's answer came. The last
// member's coach is now forgotten as the next one's read starts (as the two
// links below do), every step of the read is made as [uid] and kept only while
// [uid] is signed in, and screens draw it through [ownedAssignedCoachProvider]
// (whose answer is tagged with the member it was read for).
final assignedCoachProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // Watched twice on purpose: see payment_provider.dart's note on
  // [paymentAccountProvider] (a change not yet flushed is then a reload).
  ref.watch(paymentAccountProvider);
  ref.read(_coachOwner).become(uid, (v) => ref.state = v);
  if (uid == null) return null;
  {
    _mustStillBe(uid, 'reading the coach');
    // A client may have several active coaches now; this returns the primary
    // (most recent) one for single-coach UI. Use myCoachesProvider for the list.
    final rel = await _db
        .from('coach_client_relationships')
        .select('coach_id, status')
        .eq('client_id', uid)
        .eq('status', 'active')
        .order('activated_at', ascending: false, nullsFirst: false)
        .limit(1)
        .maybeSingle();
    _mustStillBe(uid, 'reading the coach');
    final coachId = rel?['coach_id'] as String?;
    if (coachId == null) return null;
    // H-06 / 3A-7: repointed at public_profiles, which never carries email.
    final coach = await _db
        .from('public_profiles')
        .select('id, first_name, last_name, avatar_url, coach_title, coach_bio, specialties, certifications, pricing_monthly, years_experience, rating_avg')
        .eq('id', coachId)
        .maybeSingle();
    _mustStillBe(uid, 'reading the coach');
    return coach;
  }
});

/// P0-RM-1 · [assignedCoachProvider] as the member signed in now may see it:
/// another member's coach, or another member's failure, is never in it, and a
/// failed read is recorded once here (not by [assignedCoachProvider]: the
/// screens that already watch it through their own [ownedReadProvider] record
/// under their own names). Refresh by invalidating [assignedCoachProvider].
final ownedAssignedCoachProvider =
    ownedReadProvider(assignedCoachProvider, origin: 'assignedCoach');

/// R-RM1-04 · [ownedAssignedCoachProvider] as the state the name-addressing
/// readers decide on (`coachAddressed`, `checkinSubmitLabel`): a failure of
/// the read for the member signed in now is an [AsyncError]; a read not yet
/// answered for this member — including while another member's answer is
/// still held — is [AsyncLoading]; only this member's answer is [AsyncData].
/// Those readers watched [assignedCoachProvider] straight, and Riverpod holds
/// the last member's coach through the next member's read: B's /train empty
/// state, check-in button ("Send to" A's coach) and intake sentence could
/// name A's coach while B's read was pending.
final ownedAssignedCoachStateProvider =
    Provider<AsyncValue<Map<String, dynamic>?>>((ref) {
  final read = ref.watch(ownedAssignedCoachProvider);
  if (read.error != null) return AsyncError(read.error!, StackTrace.empty);
  if (!read.hasValue) return const AsyncLoading();
  return AsyncData(read.value);
});

// P0-FL-60c · the two coach links below are the signed-in member's or nothing:
// riverpod carries the last value through loading and error, and through the
// refresh that `invalidate` makes of a change of account it has not seen yet, so
// neither says whose a value is. Whose it was is remembered, and the last
// member's is forgotten as the next one's read starts.
class _LinkOwner {
  bool read = false;
  String? uid;

  void become(String? next,
      void Function(AsyncValue<Map<String, dynamic>?>) show) {
    if (read && uid != next) {
      show(const AsyncData(null));
      show(const AsyncLoading()); // not read is not "none"
    }
    read = true;
    uid = next;
  }
}

final _pendingOwner = Provider<_LinkOwner>((ref) => _LinkOwner());
final _coachOwner = Provider<_LinkOwner>((ref) => _LinkOwner());
final _relationshipOwner = Provider<_LinkOwner>((ref) => _LinkOwner());

/// A link is read, and kept, as [uid] only.
void _mustStillBe(String uid, String what) {
  if (_db.auth.currentUser?.id != uid) {
    throw StateError('$what: the signed-in account changed');
  }
}

// ── Pending coach request (for showing "Request Sent" state) ─────────────────
//
// A failed read is recorded and rethrown (P0-FL-60c). It used to return null,
// which is "no pending request" — the answer that offers another one.
final pendingCoachProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  ref.read(_pendingOwner).become(uid, (v) => ref.state = v);
  if (uid == null) return null;
  try {
    _mustStillBe(uid, 'reading the pending request');
    final rel = await _db
        .from('coach_client_relationships')
        .select('coach_id, status, pending_at')
        .eq('client_id', uid)
        .eq('status', 'pending')
        .maybeSingle();
    _mustStillBe(uid, 'reading the pending request');
    final coachId = rel?['coach_id'] as String?;
    if (coachId == null) return null;
    // H-06 / 3A-7: repointed at public_profiles.
    final coach = await _db
        .from('public_profiles')
        .select('id, first_name, last_name, avatar_url, coach_title')
        .eq('id', coachId)
        .maybeSingle();
    _mustStillBe(uid, 'reading the pending request');
    if (coach == null) return null;
    return {...coach, 'pending_at': rel?['pending_at']};
  } catch (e, st) {
    reportError('pendingCoachProvider', e, st);
    rethrow;
  }
});

// ── All of the client's active coaches (multi-coach support) ──────────────────
final myCoachesProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider);
  return _relSvc.getMyActiveCoaches();
});

// ── Written reviews for a coach (newest first, with reviewer name) ────────────
//
// A failed read is recorded and rethrown (P0-FL-47). It used to return [], so
// the marketplace reviews sheet told a member "No reviews yet" about a coach
// whose reviews simply could not be read. Every consumer handles the error.
final coachReviewsProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((ref, coachId) async {
  try {
    final rows = await _db
        .from('coach_reviews')
        .select('rating, review_text, created_at, client_id')
        .eq('coach_id', coachId)
        .order('created_at', ascending: false);
    final list = List<Map<String, dynamic>>.from(rows);
    if (list.isEmpty) return list;
    final ids = list.map((r) => r['client_id'] as String).toSet().toList();
    // H-06 / 3A-7: repointed at public_profiles.
    final profiles = await _db
        .from('public_profiles')
        .select('id, first_name, last_name, avatar_url')
        .inFilter('id', ids);
    // P0-FL-41: typed, so a reviewer whose profile row did not come back is an
    // empty Map<String, dynamic> — the marketplace review item casts it.
    final byId = <String, Map<String, dynamic>>{
      for (final p in List<Map<String, dynamic>>.from(profiles as List))
        p['id'] as String: p,
    };
    return [
      for (final r in list)
        {...r, 'reviewer': byId[r['client_id']] ?? const <String, dynamic>{}}
    ];
  } catch (e, st) {
    reportError('coachReviewsProvider', e, st);
    rethrow;
  }
});

// ── Coaches available to browse (accepting clients, not at capacity) ──────────
final availableCoachesProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  try {
    final coaches = await _db
        .from('public_profiles')
        .select('id, first_name, last_name, avatar_url, coach_title, bio, coach_bio, tagline, max_clients, is_accepting_clients, specialties, certifications, pricing_monthly, years_experience, rating_avg, review_count, transformation_photo_urls')
        .eq('role', 'coach')
        .eq('is_accepting_clients', true);

    final coachIds = [for (final c in coaches) c['id'] as String];

    // Cheapest active monthly package per coach — used as a pricing fallback
    // when the coach hasn't set a monthly rate on their profile.
    final lowestMonthly = <String, double>{};
    // Active clients per coach, counted as DISTINCT client_ids (duplicate or
    // orphaned relationship rows would otherwise inflate the number and diverge
    // from the coach dashboard, which counts distinct clients).
    final activeByCoach = <String, int>{};
    if (coachIds.isNotEmpty) {
      final pkgs = await _db
          .from('coach_packages')
          .select('coach_id, price')
          .inFilter('coach_id', coachIds)
          .eq('type', 'monthly')
          .eq('active', true);
      for (final p in (pkgs as List)) {
        final cid = p['coach_id'] as String;
        // M24 · NUM-01: an unreadable price ('NaN', ±Infinity, or a 1e400
        // decoded as Infinity) is no price, recorded; it failed every coach.
        final price = finiteNumberOrNull(
                p['price'], 'coach_packages.price (coach $cid)') ??
            0;
        if (price <= 0) continue;
        final cur = lowestMonthly[cid];
        if (cur == null || price < cur) lowestMonthly[cid] = price;
      }

      // Capacity comes from an aggregate RPC, not from reading the relationship
      // rows. coach_client_relationships is the authorization root and migration
      // 113 scopes it to the two parties, so a client browsing the marketplace
      // now sees zero rows for every coach but their own -- which would render
      // every full coach as available. coach_active_client_counts() returns the
      // DISTINCT active-client count per coach and nothing else.
      final counts = await _db.rpc('coach_active_client_counts',
          params: {'coach_ids': coachIds});
      for (final r in (counts as List)) {
        final coachId = r['coach_id'] as String?;
        if (coachId == null) continue;
        activeByCoach[coachId] = (r['active_clients'] as num?)?.toInt() ?? 0;
      }
    }

    // Filter out coaches at capacity
    final result = <Map<String, dynamic>>[];
    for (final c in coaches) {
      final cid = c['id'] as String;
      final active = activeByCoach[cid] ?? 0;
      final max = (c['max_clients'] as int?) ?? 20;
      // Profile rate wins; otherwise fall back to the cheapest monthly package.
      final profilePrice = finiteNumberOrNull(
              c['pricing_monthly'], 'public_profiles.pricing_monthly $cid') ??
          0;
      final effectivePrice =
          profilePrice > 0 ? profilePrice : (lowestMonthly[cid] ?? 0);
      // Bio lives in `bio` (Coach Business screen + marketplace); `coach_bio` is
      // the legacy column. Normalize to coach_bio so the UI reads one field.
      final newBio = (c['bio'] as String?)?.trim() ?? '';
      final legacyBio = (c['coach_bio'] as String?)?.trim() ?? '';
      result.add({
        ...c,
        'pricing_monthly': effectivePrice,
        'coach_bio': newBio.isNotEmpty ? newBio : legacyBio,
        'active_clients': active,
        'is_full': active >= max,
      });
    }
    return result;
  } catch (e, st) {
    // P0-FL-19. A failed read is not "no coaches": it used to return [] and
    // the intake coach step said "No coaches available right now". Recorded,
    // then rethrown so the screen shows a failure with Try again.
    reportError('coach.availableCoaches', e, st);
    rethrow;
  }
});

// ── Relationship status for the current client ────────────────────────────────
//
// A failed read is recorded and rethrown (P0-FL-60c): null is "no
// relationship", and an unread one is not that.
final clientRelationshipProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  ref.read(_relationshipOwner).become(uid, (v) => ref.state = v);
  if (uid == null) return null;
  try {
    _mustStillBe(uid, 'reading the relationship');
    final rel = await _db
        .from('coach_client_relationships')
        .select('id, coach_id, status, created_at, activated_at')
        .eq('client_id', uid)
        .order('created_at', ascending: false)
        .limit(1)
        .maybeSingle();
    _mustStillBe(uid, 'reading the relationship');
    return rel;
  } catch (e, st) {
    reportError('clientRelationshipProvider', e, st);
    rethrow;
  }
});
