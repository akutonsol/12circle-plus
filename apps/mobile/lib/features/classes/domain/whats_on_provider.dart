import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/observability/app_failure.dart';
import '../../auth/domain/auth_provider.dart';
import '../../challenges/domain/challenge_provider.dart';
import '../../dashboard/domain/still_reading.dart'
    show accountLeft, hasAuthClient, heldFor, signedInUid;
import 'class_provider.dart';
import 'whats_on.dart';

/// FIT-027 · the wiring for "What's on".
///
/// The rules live in `whats_on.dart`, which is pure and tested. This file only
/// reads three providers and hands their states to those rules.

/// Upcoming events.
///
/// **F-16: the error propagates.** This read used to live privately inside
/// `events_screen.dart` ending `catch (_) { return []; }` — which made
/// `/events`' own `error:` branch, and the "Could not load events" string it
/// already renders, **unreachable**. A failed read arrived as an empty list and
/// the screen said there were no events. The copy for the failure was written;
/// the catch made sure nobody ever saw it.
///
/// M25 · EA-I4-07: and the failure is recorded, once per read: "Could not
/// load events" was on screen and nowhere else. Not when the account changed
/// while it was asked: that is not an outage.
final whatsOnEventsProvider =
    FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // A UTC instant, as Home's Upcoming panel sends it (#89): zoneless is read as UTC.
  final now = DateTime.now().toUtc().toIso8601String();
  final asked = signedInUid();
  final Object? data;
  try {
    data = await Supabase.instance.client
        .from('events')
        .select()
        .eq('status', 'upcoming')
        .gte('event_date', now)
        // The 30 SOONEST: a bare `order()` is descending, so the limit kept the
        // furthest 30 and dropped this week's events (as #89 found on Home).
        .order('event_date', ascending: true)
        .limit(30);
  } catch (e, st) {
    if (!accountLeft(asked)) reportError('whatsOnEventsProvider', e, st);
    rethrow;
  }
  return List<Map<String, dynamic>>.from(data as List);
});

/// Which segment of the design's `All / Classes / Events / Challenges` row is
/// selected. 0 = All.
final whatsOnSegmentProvider = StateProvider<int>((ref) => 0);

/// The merged list, plus which sources failed.
///
/// ── IT WAITS FOR ALL THREE TO SETTLE ───────────────────────────────────────
/// A source that is still in flight contributes no rows, which is
/// indistinguishable from a source that returned none. Rendering before
/// everything has settled would show a list that is briefly, silently wrong —
/// and on a fast connection nobody would ever see it happen. So the screen
/// holds its loading state until every source has either a value or an error.
///
/// A refresh keeps its previous value, so `hasValue` stays true and the list
/// does not flash back to a spinner.
///
/// ── AND NOBODY ELSE'S ANSWER COUNTS (P0-FL-59f, A-25) ──────────────────────
/// Riverpod also keeps the PREVIOUS MEMBER's answer, and their failure, through
/// a sign-in switch: "Booked" and "Joined" are theirs. So each personal source
/// is judged by whose rows and whose failure it holds ([heldFor]) — by id, so a
/// token refresh or a live re-read still holds the list steady.
final whatsOnProvider = Provider<AsyncValue<WhatsOn>>((ref) {
  final uid = hasAuthClient
      ? ref.watch(currentUserProvider.select((u) => u?.id))
      : null;
  return combineWhatsOn(
    classes: heldFor(uid, ref.watch(liveClassesFromDbProvider)),
    // The same for everybody signed in.
    events: ref.watch(whatsOnEventsProvider),
    challenges: heldFor(uid, ref.watch(liveChallengesProvider)),
  );
});
