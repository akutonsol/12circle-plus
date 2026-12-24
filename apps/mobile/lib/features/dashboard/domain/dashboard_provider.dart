import '../../classes/domain/class_provider.dart' show refreshClassesProvider;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../data/dashboard_service.dart';
import '../../auth/domain/auth_provider.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/realtime/realtime.dart';

final dashboardServiceProvider = Provider<DashboardService>((ref) => DashboardService());

final dashboardDataProvider = FutureProvider<Map<String, dynamic>>((ref) async {
  final service = ref.watch(dashboardServiceProvider);
  return service.getDashboardData();
});

/// Glasses tapped today on this device, for whoever is signed in now. It did
/// not watch the user, so a second account on the same device started with the
/// first one's glasses. By uid only (P0-FL-60b): watching the whole user reset
/// the SAME member's glasses when their sign-up details were edited.
final waterIntakeProvider = StateProvider<int>((ref) {
  ref.watch(currentUserProvider.select((u) => u?.id));
  return 0;
});

/// Steps today — unknown: nothing in the app counts steps. This was a constant
/// 6240, shown to every member as their own steps with a 62% bar.
final stepsProvider = StateProvider<int?>((ref) => null);

// ── Streak (consecutive active days from daily_scores) ────────────────────────
/// Activity's day streak: the run of consecutive local calendar days in
/// [dates] (`daily_scores.score_date`, `yyyy-mm-dd`) ending today, or
/// yesterday when today has no score yet.
///
/// M18 BK-6: it measured gaps with `difference(...).inDays` from now. Across a
/// clock change a 24-hour gap is not a day: the evening after the clocks went
/// back a live streak read 0, and the night after they went forward a missed
/// day was not seen. It steps by calendar day, as M18-STREAK's
/// `habitStreakFrom` does.
@visibleForTesting
int scoreStreakFrom(List<String> dates, DateTime now) {
  final have = dates.toSet();
  String fmt(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  var day = DateTime(now.year, now.month, now.day);
  if (!have.contains(fmt(day))) day = DateTime(day.year, day.month, day.day - 1);
  var streak = 0;
  while (have.contains(fmt(day))) {
    streak++;
    day = DateTime(day.year, day.month, day.day - 1);
  }
  return streak;
}

final streakProvider = FutureProvider<int>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // Live on `daily_scores` (037's publication): see todayScoreProvider.
  // Not on its first value (0): that read everything a second time on mount,
  // and one outage was recorded twice.
  watchTableChanges(ref, 'daily_scores');
  if (uid == null) return 0;
  try {
    // M25 · W6 · PS-I4-09: newest first, a page of 90 days at a time, until the
    // run has ended inside what was read (as progress_screen's
    // _readPhotoStreak): it was counted over the newest 90 only.
    const page = 90;
    final now = DateTime.now();
    final dates = <String>[];
    (String, String)? ends; // the last page's first and last day
    for (var from = 0;; from += page) {
      // The next page is this member's days asked for on whoever is signed in.
      if (from > 0 && Supabase.instance.client.auth.currentUser?.id != uid) {
        throw StateError('streakProvider: the signed-in account changed');
      }
      final rows = await Supabase.instance.client
          .from('daily_scores')
          .select('score_date, total_score')
          .eq('user_id', uid)
          .gt('total_score', 0)
          .order('score_date', ascending: false)
          .range(from, from + page - 1);
      final got = [for (final row in rows as List) row['score_date'] as String];
      // One row per day (UNIQUE(user_id, score_date)): a page that begins and
      // ends with the last page's days is that page again (a server not
      // honouring the range), which would be asked for without end. W6b
      // (REVIEW_W6 F4), readAllRows-style but not its exact rule (TIDY2,
      // REVIEW_W6b N1): readAllRows compares the `id`s of full pages only;
      // this compares the same (first, last) days of every page with rows. A
      // day scored ahead of the read between two pages only shifts the next
      // one by a day, and that read is correct (scoreStreakFrom counts the
      // repeated day once).
      if (got.isNotEmpty) {
        if ((got.first, got.last) == ends) {
          throw StateError('paged read did not advance: the page at offset '
              '$from repeats the one before it');
        }
        ends = (got.first, got.last);
      }
      dates.addAll(got);
      final streak = scoreStreakFrom(dates, now);
      if (got.length < page || streak == 0) return streak;
      // The run is over once a day before its first day has been read.
      if (DateTime.parse(got.last)
          .isBefore(DateTime(now.year, now.month, now.day - streak))) {
        return streak;
      }
    }
  } catch (e, st) {
    // P0-FL-60b · was `return 0`: a failed read told the member their streak
    // was gone.
    reportError('streakProvider', e, st);
    rethrow;
  }
});

/// P0-FL-60b · a read, for the member signed in NOW. Riverpod keeps the
/// previous member's value (and error) while the next one's read is in flight
/// or after it failed; neither is shown here. A failed refresh for the same
/// member keeps their value, beside the error.
typedef MemberRead<T> = ({T? value, Object? error, bool busy});

extension MemberReadAnswer<T> on MemberRead<T> {
  /// As one answer, for a reader that shows no kept value beside a failure.
  AsyncValue<T> get answer {
    final e = error, v = value;
    if (e != null) return AsyncError(e, StackTrace.empty);
    return v == null ? AsyncLoading<T>() : AsyncData(v);
  }
}

/// Whose answer a read last gave (and the failure, if it was one), and whose the
/// last value was. Outlives the provider that keeps it up to date (it is what
/// that provider remembers from one answer to the next); the uid beside each
/// field is what makes reading it safe for anybody else.
class _ReadOwner<T extends Object> {
  Object? error;
  String? settledFor;
  T? value;
  String? valueOf;
}

/// [provider] (which must follow the signed-in uid) as a [MemberRead].
///
/// Only a FINISHED read says whose it is: invalidated before the change of
/// account is flushed, [provider] is `AsyncData(isLoading)` of the last
/// member's under the next one's uid. And the uid is watched here: a listener
/// is not told when `AsyncData(isLoading)` becomes `AsyncLoading`.
///
/// Auto-disposed: a closed panel's read is not made again for the next member.
AutoDisposeProvider<MemberRead<T>> forMember<T extends Object>(
    FutureProvider<T> provider) {
  final ownerProvider = Provider<_ReadOwner<T>>((ref) => _ReadOwner<T>());
  return Provider.autoDispose<MemberRead<T>>((ref) {
    final uid = ref.watch(currentUserProvider.select((u) => u?.id));
    final read = ref.watch(provider);
    final owner = ref.watch(ownerProvider);
    if (!read.isLoading) {
      owner
        ..error = read.error
        ..settledFor = uid;
      if (!read.hasError) {
        owner
          ..value = read.requireValue
          ..valueOf = uid;
      }
    }
    return (
      value: owner.valueOf == uid ? owner.value : null,
      error: owner.settledFor == uid ? owner.error : null,
      busy: read.isLoading,
    );
  });
}

final memberStreakProvider = forMember(streakProvider);

// ── Upcoming Classes (next 5 from Supabase) ───────────────────────────────────
//
// "Next" needs both halves of the query. `.order()` sorts DESCENDING unless
// told otherwise (postgrest-dart), so with `limit(5)` these were the five
// FURTHEST away, latest first; and a local time sent with no zone is read by
// Postgres as UTC, which moved "now" by the UTC offset. Same for events below.
final upcomingClassesProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // Read again when a coach creates or cancels a class (the bump Classes
  // already follows). Nothing re-read this, so the Directory's and Activity's
  // Upcoming kept the old five until the app restarted.
  ref.watch(refreshClassesProvider);
  // P0-FL-60b · read for whoever is signed in: another member's failure (or
  // rows) is not theirs. Shown through [memberUpcomingClassesProvider].
  ref.watch(currentUserProvider.select((u) => u?.id));
  try {
    final now = DateTime.now().toUtc().toIso8601String();
    final rows = await Supabase.instance.client
        .from('classes')
        .select('*, public_profiles!coach_id(first_name, last_name)')
        .gte('scheduled_at', now)
        .order('scheduled_at', ascending: true)
        .limit(5);
    return List<Map<String, dynamic>>.from(rows as List);
  } catch (e, st) {
    // P0-FL-60b · was `return []`: a failed read was "no upcoming classes".
    reportError('upcomingClassesProvider', e, st);
    rethrow;
  }
});

final memberUpcomingClassesProvider = forMember(upcomingClassesProvider);

// ── Upcoming Events (next 5 from Supabase) ────────────────────────────────────
final upcomingEventsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider.select((u) => u?.id)); // as classes above
  try {
    final now = DateTime.now().toUtc().toIso8601String();
    final rows = await Supabase.instance.client
        .from('events')
        .select()
        .gte('event_date', now)
        .order('event_date', ascending: true)
        .limit(5);
    return List<Map<String, dynamic>>.from(rows as List);
  } catch (e, st) {
    reportError('upcomingEventsProvider', e, st);
    rethrow;
  }
});

final memberUpcomingEventsProvider = forMember(upcomingEventsProvider);

// ── Motivational quotes (rotates daily) ──────────────────────────────────────
const _quotes = [
  ('The only bad workout is the one that didn\'t happen.', 'Unknown'),
  ('Push yourself because no one else is going to do it for you.', 'Unknown'),
  ('Success starts with self-discipline.', 'Unknown'),
  ('Your body can stand almost anything. It\'s your mind that you have to convince.', 'Unknown'),
  ('Don\'t stop when you\'re tired. Stop when you\'re done.', 'Unknown'),
  ('The harder you work, the better you get.', 'Unknown'),
  ('Train insane or remain the same.', 'Unknown'),
];

final motivationalQuoteProvider = Provider<({String quote, String author})>((ref) {
  final idx = DateTime.now().day % _quotes.length;
  final q = _quotes[idx];
  return (quote: q.$1, author: q.$2);
});
