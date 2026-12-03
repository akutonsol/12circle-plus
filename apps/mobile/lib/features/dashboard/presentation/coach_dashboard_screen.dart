import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../auth/domain/auth_provider.dart';
import '../../../core/realtime/realtime.dart';
import '../../checkins/domain/checkin_provider.dart' hide heldFor, ownedRead;
import '../../messaging/data/messaging_service.dart';
import '../../messaging/domain/messaging_provider.dart';
import '../../coach/data/coach_relationship_service.dart'
    show AccountChangedError, refusalToSay;
import '../../payments/presentation/checkout_launcher.dart'
    show recordOutcomeNotShown;
import '../../coach/domain/coach_ecosystem_provider.dart';
import '../../coach/presentation/coach_business_screen.dart';
import '../../coach/presentation/coach_availability_screen.dart';
import 'client_detail_screen.dart';
import '../../../core/widgets/named_icon_button.dart';
import '../domain/coach_triage_provider.dart';
import 'widgets/needs_you_today.dart';
import '../../checkins/domain/checkin_columns.dart';
import '../domain/checked_in_week.dart';
import '../domain/still_reading.dart';
import '../domain/session_as_log.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';

const _bg      = Color(0xFF030303);
const _card    = Color(0xFF0E0B16);
const _border  = Color(0xFF1A1020);
const _brand   = Color(0xFFA855F7);
const _white   = Colors.white;
const _muted   = Color(0xFFCFC2D6);
const _primary = Color(0xFFDDB7FF);
const _tertiary= Color(0xFF6FFBBE);
const _error   = Color(0xFFFFB4AB);

// ── Providers ─────────────────────────────────────────────────────────────────
final _supabase = Supabase.instance.client;

/// How soon a notifications stream that ended is opened again, doubling while
/// it keeps failing (the same back-off as the client's NotificationService).
const _notifFirstRetry = Duration(seconds: 2);
const _notifMaxRetry = Duration(minutes: 1);

/// The signed-in coach's notifications, live.
///
/// P0-FL-14 · a failed read is an ERROR here, never an empty list. It used to
/// end `.handleError((_) => [])` / `catch (_) { return Stream.value([]); }`, so
/// a failed fetch read as "No notifications yet" and the bell as 0 unread.
///
/// supabase's `.stream()` also ends for good after a failed fetch, at start or
/// on a reconnect. As the client side does (NotificationService
/// .streamNotifications), the stream is opened again when it ends, backing off
/// while it keeps failing; the error still reaches the consumers in between,
/// and `ref.invalidate` (the sheet's Try again) opens a fresh one at once.
/// How many of the coach's newest notifications the dashboard keeps live (N9).
const coachNotificationsShown = 50;

final coachNotificationsProvider = StreamProvider<List<Map<String, dynamic>>>((ref) {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  // P0-FL-59f: by id only, and the rows are marked as theirs.
  final owner = ref.watch(currentUserProvider.select((u) => u?.id));
  final uid = _supabase.auth.currentUser?.id;
  if (uid == null) return Stream.value([]);
  return reopenWhenDone(
    () => _supabase
        .from('notifications')
        .stream(primaryKey: ['id'])
        .eq('recipient_id', uid)
        .order('created_at', ascending: false)
        // N9 · bounded: the newest [coachNotificationsShown], newest first. It
        // read EVERY notice the coach ever had, on open and on each reconnect.
        .limit(coachNotificationsShown)
        .map((rows) => ownedBy(owner, List<Map<String, dynamic>>.from(rows))),
    origin: 'coachNotificationsProvider',
  ).handleError((Object e, StackTrace st) {
    markFailure(owner, e); // whose failure it is, as the rows say whose they are
    Error.throwWithStackTrace(e, st);
  });
});

/// [open]'s stream, opened again each time it ends: after [first], doubling
/// while it keeps ending without data, capped at [max], and back to [first]
/// once data arrives. Every error is reported under [origin] and passed on —
/// never swallowed into an empty value. Cancelling stops the retries.
@visibleForTesting
Stream<T> reopenWhenDone<T>(
  Stream<T> Function() open, {
  required String origin,
  Duration first = _notifFirstRetry,
  Duration max = _notifMaxRetry,
}) {
  late final StreamController<T> out;
  StreamSubscription<T>? sub;
  Timer? retry;
  var delay = first;
  void fail(Object e, StackTrace st) {
    reportError(origin, e, st);
    if (!out.isClosed) out.addError(e, st);
  }

  void subscribe() {
    try {
      sub = open().listen(
        (value) {
          delay = first;
          if (!out.isClosed) out.add(value);
        },
        onError: fail,
        onDone: () {
          if (out.isClosed) return;
          retry = Timer(delay, subscribe);
          delay = delay * 2 > max ? max : delay * 2;
        },
      );
    } catch (e, st) {
      fail(e, st);
    }
  }

  out = StreamController<T>(
    onListen: subscribe,
    onCancel: () {
      retry?.cancel();
      out.close();
      return sub?.cancel();
    },
  );
  return out.stream;
}

/// Unread notifications for the bell. `null` = unknown: the read failed, and
/// a failure must not be shown as "0 unread" (P0-FL-14). While the first read
/// is still in flight the bell shows no count, as it always has — and so it is
/// while the rows, or the failure, held are another coach's (P0-FL-59f): which
/// state holds them does not say whose they are.
///
/// RM-2 (C15-63c-02) · `null` also while it is still being read: the `0` this
/// answered then meant "zero unread", a number nobody had read. A number comes
/// only from rows read for the signed-in coach. Whether the unknown is a
/// failure (the bell's muted dot) is [unreadNotificationCheckFailedProvider].
final unreadNotificationCountProvider = Provider<int?>((ref) {
  final async = ref.watch(_unreadNotificationsHeldProvider);
  if (async.hasError || !async.hasValue) return null;
  return async.requireValue.where((n) => n['read'] == false).length;
});

/// True when the signed-in coach's own notifications read failed (P0-FL-14):
/// the bell says "couldn't check". Not while it is merely still being read,
/// and never for a failure held from another coach (P0-FL-59f).
final unreadNotificationCheckFailedProvider = Provider<bool>(
    (ref) => ref.watch(_unreadNotificationsHeldProvider).hasError);

/// The coach's notifications as far as they are the signed-in coach's.
final _unreadNotificationsHeldProvider =
    Provider<AsyncValue<List<Map<String, dynamic>>>>((ref) => heldFor(
        hasAuthClient
            ? ref.watch(currentUserProvider.select((u) => u?.id))
            : null,
        ref.watch(coachNotificationsProvider)));

// F-15/F-16: the error propagates. These four reads ended `catch { return []; }`,
// so a failure reached `/coach-dashboard` as "no clients", "no check-ins" and
// "no workouts" — a coach told their whole roster had vanished. `clientIds
// .isEmpty` is still an early empty list, because having no clients IS a real
// answer and must stay distinguishable from the read having failed.
final coachClientsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  // P0-FL-59f: by id only, and the rows are marked as theirs (here and in the
  // two weekly reads below).
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // Live: re-fetch when a relationship changes (new client, status flip).
  ref.watch(tableTickerProvider('coach_client_relationships'));
  return ownedRead(uid, () async {
    final coachId = _supabase.auth.currentUser?.id;
    if (coachId == null) return [];
    // Only fetch clients with an active relationship to this coach
    final rels = await _supabase
        .from('coach_client_relationships')
        .select('client_id')
        .eq('coach_id', coachId)
        .eq('status', 'active');
    final clientIds = (rels as List).map((r) => r['client_id'] as String).toList();
    if (clientIds.isEmpty) return [];
    // Every field the dashboard reads from a roster row, fetched. The select
    // named six columns while the risk counts read `risk_level`, the retention
    // figure `created_at` and the program figures `coaching_mode` and
    // `program_name` — so High Risk and At-Risk were always 0, the PAR-Q
    // warning never fired, and Program Rate and Retention were always 0%.
    final data = await _supabase
        .from('user_profiles')
        .select('id, first_name, last_name, email, avatar_url, role, '
            'risk_level, coaching_mode, created_at')
        .inFilter('id', clientIds);
    // `program_name` is no column (no migration adds one): a client has a
    // program when they have an ACTIVE assignment (`assignProgram`).
    final assigned = await _supabase
        .from('workout_program_assignments')
        .select('client_id, workout_programs(name)')
        .inFilter('client_id', clientIds)
        .eq('status', 'active')
        // N6 · newest assignment first (ties by id), and the FIRST one per
        // client is kept: with two active assignments the roster named
        // whichever row the server happened to return last.
        .order('assigned_at', ascending: false)
        .order('id', ascending: false);
    final programOf = <String, String>{};
    for (final a in (assigned as List)) {
      programOf.putIfAbsent(a['client_id'] as String,
          () => ((a['workout_programs'] as Map?)?['name'] as String?) ?? 'Program');
    }
    return [
      for (final c in List<Map<String, dynamic>>.from(data))
        {...c, 'program_name': programOf[c['id']]},
    ];
  });
});

// The signed-in coach's ACTIVE client ids (empty if none).
Future<List<String>> _coachClientIds() async {
  final coachId = _supabase.auth.currentUser?.id;
  if (coachId == null) return [];
  final rels = await _supabase
      .from('coach_client_relationships')
      .select('client_id')
      .eq('coach_id', coachId)
      .eq('status', 'active');
  return (rels as List).map((r) => r['client_id'] as String).toList();
}

Widget _riskPill(String label, Color color) => Container(
  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
  decoration: BoxDecoration(
    color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(20),
    border: Border.all(color: color.withValues(alpha: 0.4))),
  child: Text(label, style: TextStyle(color: color, fontSize: 10, fontWeight: FontWeight.w700)));

// AI coaching signals for the coach's active clients (risk/adherence/last brief).
//
// Server-side signals only (the `coach_client_ai_signals` RPC): nothing here
// predicts, evaluates or builds anything.
final coachAiSignalsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: the RPC answers for `auth.uid()`; recompute for whoever is
  // signed in now, not the coach whose clients' risk this last showed.
  ref.watch(currentUserProvider.select((u) => u?.id));
  ref.watch(tableTickerProvider('coach_client_relationships'));
  // P0-FL-62c: the rows (and a failure) are marked as the coach's whose token
  // asked — the auth client's id as the request goes out, which a provider
  // that has not heard of a switch yet would get wrong. Riverpod keeps them
  // through the next coach's read and its failure; the card draws them for
  // their own coach only.
  final asker = _supabase.auth.currentUser?.id;
  try {
    return await ownedRead(asker, () async {
      final data = await _supabase.rpc('coach_client_ai_signals');
      return List<Map<String, dynamic>>.from(data as List);
    });
  } catch (e, st) {
    reportError('coachAiSignalsProvider', e, st);
    rethrow;
  }
});

/// What of [read] the AI signals card may draw for [uid] (the watched id):
/// rows, or a failure, of [uid]'s own read only ([heldFor]) — and nothing
/// while the auth client already names someone else, before [uid] has heard.
AsyncValue<List<Map<String, dynamic>>> _aiSignalsFor(
    String? uid, AsyncValue<List<Map<String, dynamic>>> read) {
  if (hasAuthClient && !stillSignedIn(uid)) {
    return const AsyncLoading<List<Map<String, dynamic>>>();
  }
  return heldFor(uid, read);
}

/// What of [read] the "Needs you today" card may draw for [uid] (the watched
/// id): rows, or a failure, of [uid]'s own read only ([heldFor]) — and nothing
/// while the auth client already names someone else, before [uid] has heard.
AsyncValue<List<T>> _triageFor<T>(String? uid, AsyncValue<List<T>> read) {
  if (hasAuthClient && !stillSignedIn(uid)) return AsyncLoading<List<T>>();
  return heldFor(uid, read);
}

final clientCheckinsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // #163 · Live: a client submitting this week's check-in shows without reopening
  // the dashboard (weekly_checkins is published for realtime).
  ref.watch(tableTickerProvider('weekly_checkins'));
  return ownedRead(uid, () async {
    final ids = await _coachClientIds();
    if (ids.isEmpty) return []; // no clients → no data (was showing ALL platform check-ins)
    // PD-B01: there is no daily check-in. This read `checkins`, which has never
    // existed, so the coach's check-in panel was permanently empty. It now reads
    // the table the member screen actually writes: check-ins SUBMITTED THIS
    // WEEK. The stat it feeds is labelled "Checked In", not "today", so no
    // wording had to change.
    final today = DateTime.now();
    final weekStart = DateTime(today.year, today.month, today.day - (today.weekday - 1));
    // C7: a week the coach has replied to is still a week checked in.
    final data = await _supabase
        .from('weekly_checkins')
        .select()
        .inFilter('user_id', ids)
        .inFilter('status', kCheckedInStatuses)
        .gte('week_start_date', weekStart.toIso8601String().split('T')[0])
        .order('submitted_at', ascending: false);
    return List<Map<String, dynamic>>.from(data);
  });
});

/// The coach's clients' completed sessions this week.
///
/// ── WHY THIS READS `workout_sessions` AND NOT `workout_logs` ──────────────
/// `workout_logs` carries **one** policy — `003:193`,
/// `USING (user_id = auth.uid())` — and no coach clause exists in any of the
/// 131 migrations. An RLS-filtered SELECT is not an error: PostgREST answers
/// `200` with `[]`. So this provider returned an empty list for **every coach,
/// always**, and `_buildWorkoutsTab` rendered "No workouts this week" as a
/// fact. Not a failure a retry could fix — a confident, permanent, wrong zero.
///
/// `workout_sessions` answers the same question and a coach is **authorized**
/// to ask it: `100_rls_harden_client_data.sql` grants
/// `USING (user_id = auth.uid() OR public.is_active_coach_of(user_id))`
/// FOR SELECT. That helper binds `coach_id` to `auth.uid()` and requires an
/// active relationship row, and `113:223` revokes `authenticated` from
/// `coach_client_relationships` entirely — so unlike F-21's shape, the caller
/// cannot forge the relationship that would satisfy it.
///
/// Both tables are written on the same completion — `active_workout_screen`
/// calls `logWorkout()` at :649 and `completeSession()` at :653 — so nothing
/// is lost by reading the one a coach may actually see.
///
/// Two deliberate narrowings:
///
///   * **`status = 'completed'`.** The table also holds `in_progress` and
///     `abandoned` rows, whose `completed_at` is null. Unfiltered, the tab's
///     `w['completed_at'] != null ? parse : DateTime.now()` fallback would
///     render an abandoned session as "0m ago" — a workout the client did not
///     finish, shown as one they just did.
///   * **explicit columns.** `workout_sessions` has gained five columns since
///     001 (`workout_name`, `total_exercises`, `total_sets`, `completed_sets`,
///     `calories_burned`). A bare `select()` would have pulled each one into a
///     coach surface as it landed, with nobody deciding.
final clientWorkoutLogsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // #163 · Live: a client finishing a workout shows without reopening the dashboard
  // (workout_sessions is published for realtime).
  ref.watch(tableTickerProvider('workout_sessions'));
  return ownedRead(uid, () async {
    final ids = await _coachClientIds();
    if (ids.isEmpty) return []; // no clients → no data (was showing ALL platform workouts)
    final now = DateTime.now();
    final startOfWeek = now.subtract(Duration(days: now.weekday - 1));
    final start = DateTime(startOfWeek.year, startOfWeek.month, startOfWeek.day);
    final data = await _supabase
        .from('workout_sessions')
        .select('user_id, workout_title, completed_at, duration_seconds')
        .inFilter('user_id', ids)
        .eq('status', 'completed')
        // The instant of local Monday midnight. A zoneless string is read as
        // UTC, so the week began at Monday 00:00 UTC, not the coach's Monday.
        .gte('completed_at', start.toUtc().toIso8601String())
        .order('completed_at', ascending: false);
    // `duration_seconds` here; `duration_minutes` on the old table. Converted
    // at the boundary so the four call sites below are untouched.
    return [
      for (final row in data as List)
        sessionAsWorkoutLog(Map<String, dynamic>.from(row as Map))
    ];
  });
});

// ── Coach Dashboard Screen ────────────────────────────────────────────────────
class CoachDashboardScreen extends ConsumerStatefulWidget {
  const CoachDashboardScreen({super.key});
  @override
  ConsumerState<CoachDashboardScreen> createState() => _CoachDashboardScreenState();
}

class _CoachDashboardScreenState extends ConsumerState<CoachDashboardScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 5, vsync: this);
    // Force refresh on load
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.invalidate(coachClientsProvider);
      ref.invalidate(clientCheckinsProvider);
      ref.invalidate(clientWorkoutLogsProvider);
      ref.invalidate(coachSubmittedCheckinsProvider);
      ref.invalidate(pendingRequestsProvider);
      ref.invalidate(coachLeaderboardProvider);
    });
  }

  @override
  void dispose() { _tabs.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final clients  = ref.watch(coachClientsProvider);
    final checkins = ref.watch(clientCheckinsProvider);
    final workouts = ref.watch(clientWorkoutLogsProvider);
    // P0-FL-59f: each failed read is recorded once, when it settles, as the
    // other tabs' reads are.
    for (final (name, provider) in [
      ('clients', coachClientsProvider),
      ('checkins', clientCheckinsProvider),
      ('workouts', clientWorkoutLogsProvider),
    ]) {
      ref.listen(provider, (previous, next) {
        if (_settledFailure(previous, next)) {
          reportError('CoachDashboardScreen.$name', next.error!, next.stackTrace);
        }
      });
    }

    // F-15: a failed read must not become "no clients". These three reads
    // decide what a coach is told about their entire roster, and a failure
    // arriving as an empty list told them it had vanished. `.valueOrNull` is
    // kept — these are the reads EC-G8 already counts — but a failure is now
    // tracked alongside it so the screen can tell the two apart.
    //
    // P0-FL-59f: held rows count only when they were read for the coach signed
    // in NOW — Riverpod keeps the previous coach's through a switch, its wait
    // and its failure. This coach's own rows are kept through a re-read that
    // fails, with a line saying they may be out of date. The id is watched only
    // when there is a marked list to check against it (as
    // [confirmedCurrentProfileProvider] does): with none there is nothing to
    // confirm, and the reads themselves already follow the account.
    final heldOwner =
        ownerOfHeld(clients) ?? ownerOfHeld(checkins) ?? ownerOfHeld(workouts);
    final uid = heldOwner == null
        ? null
        : ref.watch(currentUserProvider.select((u) => u?.id));
    bool mine(AsyncValue<List<Map<String, dynamic>>> v) {
      final owner = ownerOfHeld(v);
      return owner != null && owner == uid;
    }
    bool othersRows(AsyncValue<List<Map<String, dynamic>>> v) =>
        ownerOfHeld(v) != null && !mine(v);
    // Nor is the previous coach's failure this one's (a read invalidated while
    // the switch is unflushed holds it as an AsyncError).
    bool failedFor(AsyncValue<List<Map<String, dynamic>>> v) =>
        v is AsyncError && !mine(v) && !leftBehind(v);
    final clientsFailed  = failedFor(clients);
    final checkinsFailed = failedFor(checkins);
    final workoutsFailed = failedFor(workouts);
    final failed = clientsFailed || checkinsFailed || workoutsFailed;
    final clientList    = clientsFailed  || othersRows(clients)  ? const <Map<String, dynamic>>[] : (clients.valueOrNull  ?? []);
    final checkinList   = checkinsFailed || othersRows(checkins) ? const <Map<String, dynamic>>[] : (checkins.valueOrNull ?? []);
    final workoutList   = workoutsFailed || othersRows(workouts) ? const <Map<String, dynamic>>[] : (workouts.valueOrNull ?? []);
    // D4: nor may a read still in flight. Until each list arrives, its tab and
    // its count say so instead of "none".
    final clientsReading  = stillReading(clients, uid: uid);
    final checkinsReading = stillReading(checkins, uid: uid);
    final workoutsReading = stillReading(workouts, uid: uid);
    // Re-reads that failed over rows still shown. `hasError`, not `is
    // AsyncError`: while one is read AGAIN (a retry, a live tick) the failure
    // is still the last word on what is shown, and its card says it is busy.
    List<AsyncValue<Object?>> staleAmong(
            List<AsyncValue<List<Map<String, dynamic>>>> reads) =>
        [for (final v in reads) if (v.hasError && mine(v)) v];
    // Said on the tabs that show those rows only, by tab index. (The names on
    // Check-Ins and Workouts are the roster's.)
    final staleOf = {
      0: staleAmong([clients, checkins, workouts]),
      2: staleAmong([clients, checkins]),
      3: staleAmong([clients, workouts]),
    };
    // Nor a failed one: a count over the empty stand-in is not a count.
    final clientsUnknown  = clientsReading  || clientsFailed;
    final checkinsUnknown = checkinsReading || checkinsFailed;
    final workoutsUnknown = workoutsReading || workoutsFailed;

    // Stats
    final checkedInThisWeek = checkinList.map((c) => c['user_id']).toSet().length;
    // C7: a reviewed week leaves "Needs Attention" (it stays in "Checked In").
    final needsAttention  = checkinList.where((c) => !reviewedByCoach(c) &&
      ((checkinEnergy(c)?.toInt() ?? 5) <= 2 || (c['stress_level'] as int? ?? 0) >= 4)).length;
    final workoutsThisWeek = workoutList.length;

    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(child: Column(children: [
        // ── Header ──
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: [Color(0xFF160E26), Color(0xFF0A0712), _card]),
            border: Border(bottom: BorderSide(color: _border))),
          child: Column(children: [
            Row(children: [
              GestureDetector(
                onTap: () => context.push('/profile'),
                child: Container(
                  width: 44, height: 44,
                  padding: const EdgeInsets.all(2),
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(
                      colors: [_brand, Color(0xFF6FFBBE)],
                      begin: Alignment.topLeft, end: Alignment.bottomRight)),
                  child: Container(
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle, color: Color(0xFF2A1A4E)),
                    child: ClipOval(
                      child: () {
                        // P0-FL-45b: this member's row only — never the
                        // previous member's avatar held through a re-read.
                        final av = (ref.watch(confirmedCurrentProfileProvider)?['avatar_url'] as String?)?.trim();
                        return (av != null && av.isNotEmpty)
                          ? Image.network(av, fit: BoxFit.cover, width: 40, height: 40,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.person, color: _primary, size: 22))
                          : const Icon(Icons.person, color: _primary, size: 22);
                      }())),
                ),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text("Coach Dashboard",
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: _white, fontSize: 17,
                      fontWeight: FontWeight.w700)),
                  Text(ref.watch(currentUserDisplayNameProvider),
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: _primary.withValues(alpha: 0.7), fontSize: 12)),
                ]),
              ),
              const Spacer(),
              // FIT-032 declares "Messages" and "Notifications" as named
              // controls. The bell shipped as a bare GestureDetector + Icon —
              // an A-G8 site, and the coverage tool read it as present only
              // because `Icons.notifications_outlined` contains the word.
              NamedIconButton(
                label: 'Messages',
                onTap: () => context.go('/messages'),
                child: Container(
                  width: 36, height: 36,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.06),
                    shape: BoxShape.circle),
                  child: const Icon(Icons.chat_bubble_outline,
                      color: _white, size: 18)),
              ),
              const SizedBox(width: 8),
              // Notification bell
              NamedIconButton(
                // P0-FL-14 (UX-1) · the muted dot is visual only; a screen
                // reader hears that the unread count is unknown.
                label: ref.watch(unreadNotificationCheckFailedProvider)
                    ? "Notifications — couldn't check for new ones"
                    : 'Notifications',
                onTap: () => _showNotificationsSheet(context),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 36, height: 36,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.06),
                        shape: BoxShape.circle),
                      child: const Icon(Icons.notifications_outlined, color: _white, size: 18)),
                    // P0-FL-14 · unknown (the read failed) is not 0: a small,
                    // quiet muted dot, no number and no alarm red. The sheet
                    // says what happened and offers Try again.
                    if (ref.watch(unreadNotificationCheckFailedProvider))
                      Positioned(
                        key: const ValueKey('coach-bell-unread-unknown'),
                        top: 0, right: 0,
                        child: Container(
                          width: 8, height: 8,
                          decoration: BoxDecoration(
                            color: _muted.withValues(alpha: 0.6),
                            shape: BoxShape.circle,
                            border: Border.all(color: _card, width: 1.5))))
                    // RM-2 · a number only once one was read (null: not yet).
                    else if (ref.watch(unreadNotificationCountProvider)
                        case final unread? when unread > 0)
                      Positioned(
                        top: -2, right: -2,
                        child: Container(
                          width: 16, height: 16,
                          decoration: BoxDecoration(
                            color: _error,
                            shape: BoxShape.circle,
                            border: Border.all(color: _card, width: 1.5)),
                          alignment: Alignment.center,
                          child: Text(
                            unread > 9 ? '9+' : '$unread',
                            style: const TextStyle(color: Colors.white,
                              fontSize: 8, fontWeight: FontWeight.w800)))),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // All coach tools live behind one menu — keeps the header clean
              // and overflow-proof on any width.
              GestureDetector(
                onTap: () => _showCoachToolsSheet(context, ref),
                child: Container(
                  width: 36, height: 36,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [_brand, Color(0xFF6D28D9)],
                      begin: Alignment.topLeft, end: Alignment.bottomRight),
                    shape: BoxShape.circle,
                    boxShadow: [BoxShadow(
                      color: _brand.withValues(alpha: 0.45),
                      blurRadius: 12, offset: const Offset(0, 2))]),
                  child: const Icon(Icons.grid_view_rounded, color: _white, size: 18))),
            ]),
            const SizedBox(height: 14),
            TabBar(
              controller: _tabs,
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              padding: EdgeInsets.zero,
              indicatorSize: TabBarIndicatorSize.label,
              indicator: const UnderlineTabIndicator(
                borderSide: BorderSide(color: _brand, width: 3),
                insets: EdgeInsets.symmetric(horizontal: 4)),
              labelColor: _white,
              unselectedLabelColor: _muted,
              labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
              unselectedLabelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              tabs: [
                const Tab(text: "Clients"),
                // P0-FL-6: a failed read is not "no pending requests". The
                // label says it could not load; loading claims no count. A
                // reload (accept/decline, a live change) keeps the last count
                // rather than flickering the dot off.
                // P0-FL-59f: kept for the coach it was read for only — a held
                // dot, or a held failure, is not the next coach's, whatever
                // state holds it.
                heldFor(_watchedUid(), ref.watch(pendingRequestsProvider)).when(
                  skipLoadingOnReload: true,
                  data: (r) => r.isNotEmpty
                      ? Tab(child: Semantics(
                          label: "Requests — new",
                          excludeSemantics: true,
                          child: const Text("Requests ●")))
                      : const Tab(text: "Requests"),
                  loading: () => const Tab(text: "Requests"),
                  error: (_, __) => Tab(
                    child: Semantics(
                      label: "Requests — couldn't load",
                      excludeSemantics: true,
                      child: Builder(builder: (c) => Row(
                        mainAxisSize: MainAxisSize.min, children: [
                          const Text("Requests"),
                          const SizedBox(width: 4),
                          Icon(Icons.error_outline, color: _error,
                              size: MediaQuery.textScalerOf(c).scale(16)),
                        ]))))),
                const Tab(text: "Check-Ins"),
                const Tab(text: "Workouts"),
                const Tab(text: "Leaderboard"),
              ]),
          ])),

        // ── Summary strip ──
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          color: const Color(0xFF08050F),
          child: Row(children: [
            _SummaryChip(
              icon: Icons.people_outline,
              label: "Clients",
              value: clientsUnknown ? '—' : "${clientList.length}",
              color: _primary),
            const SizedBox(width: 8),
            _SummaryChip(
              icon: Icons.check_circle_outline,
              label: "Checked In",
              value: checkinsUnknown ? '—' : "$checkedInThisWeek",
              color: _tertiary),
            const SizedBox(width: 8),
            _SummaryChip(
              icon: Icons.warning_amber_outlined,
              label: "Needs Attention",
              value: checkinsUnknown ? '—' : "$needsAttention",
              color: needsAttention > 0 ? _error : _muted),
            const SizedBox(width: 8),
            _SummaryChip(
              icon: Icons.fitness_center_outlined,
              label: "Workouts",
              value: workoutsUnknown ? '—' : "$workoutsThisWeek",
              color: _brand),
          ])),

        // Scrolls inside its own share, so at large text it cannot push the
        // tabs off a small screen.
        AnimatedBuilder(
          animation: _tabs,
          builder: (context, _) {
          final stale = staleOf[_tabs.index] ?? const [];
          if (stale.isEmpty) return const SizedBox.shrink();
          return ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.3),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: SectionLoadFailure(
                what: 'the latest client activity',
                error: stale.first.error,
                busy: stale.any((v) => v.isLoading),
                onRetry: () {
                  ref.invalidate(coachClientsProvider);
                  ref.invalidate(clientCheckinsProvider);
                  ref.invalidate(clientWorkoutLogsProvider);
                },
                accent: _primary,
                textColor: _white,
                mutedColor: _muted,
                detail: 'What is shown below may be out of date.')));
          }),

        // ── Tab views ──
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              _buildClientsTab(clientList, checkinList, workoutList,
                  failed: failed, reading: clientsReading,
                  owner: ownerOfHeld(clients)),
              _buildRequestsTab(),
              _buildCheckinsTab(checkinList, clientList,
                  failed: checkinsFailed, reading: checkinsReading),
              _buildWorkoutsTab(workoutList, clientList,
                  failed: workoutsFailed, reading: workoutsReading),
              _buildLeaderboardTab(),
            ])),
      ])));
  }

  /// The signed-in coach's id, watched: the state a switch leaves a read in may
  /// not be a change of that read's, so the tab that judges its rows by the id
  /// follows the id. Call from build.
  String? _watchedUid() => hasAuthClient
      ? ref.watch(currentUserProvider.select((u) => u?.id))
      : null;

  void _showNotificationsSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      // P0-FL-39 · each write asks for its rows back and THROWS when none
      // changed: a 0-row update/delete (RLS filters silently) answers exactly
      // like a done one otherwise. The sheet catches, reports and says it.
      builder: (_) => _NotificationsSheet(
        onMarkRead: (id) async {
          _expectRows(await _supabase
              .from('notifications')
              .update({'read': true})
              .eq('id', id)
              .select('id'));
        },
        onMarkAllRead: () async {
          final uid = _supabase.auth.currentUser?.id;
          if (uid == null) throw StateError('signed out');
          _expectRows(await _supabase
              .from('notifications')
              .update({'read': true})
              .eq('recipient_id', uid)
              .eq('read', false)
              .select('id'));
        },
        onDelete: (id) async {
          _expectRows(await _supabase
              .from('notifications')
              .delete()
              .eq('id', id)
              .select('id'));
        },
        onClearAll: () async {
          final uid = _supabase.auth.currentUser?.id;
          if (uid == null) throw StateError('signed out');
          _expectRows(await _supabase
              .from('notifications')
              .delete()
              .eq('recipient_id', uid)
              .select('id'));
        },
      ),
    );
  }

  void _showCoachToolsSheet(BuildContext context, WidgetRef ref) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetCtx) => Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(sheetCtx).size.height * 0.8),
        decoration: const BoxDecoration(
          color: _card,
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          border: Border(top: BorderSide(color: _border))),
        padding: EdgeInsets.fromLTRB(20, 12, 20,
            28 + MediaQuery.of(sheetCtx).padding.bottom),
        child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 40, height: 4,
            margin: const EdgeInsets.only(bottom: 18),
            decoration: BoxDecoration(
              color: _border, borderRadius: BorderRadius.circular(2))),
          Align(
            alignment: Alignment.centerLeft,
            child: Text('Coach Tools',
              style: const TextStyle(color: _white, fontSize: 18, fontWeight: FontWeight.w800))),
          const SizedBox(height: 16),
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 0.95,
            children: [
              _toolTile(sheetCtx, Icons.calendar_month_rounded, 'Availability', const Color(0xFF6FFBBE),
                () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CoachAvailabilityScreen()))),
              _toolTile(sheetCtx, Icons.business_center_rounded, 'Business', const Color(0xFFDDB7FF),
                () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CoachBusinessScreen()))),
              _toolTile(sheetCtx, Icons.fact_check_rounded, 'Compliance', const Color(0xFFFFD479),
                () => context.push('/compliance')),
              _toolTile(sheetCtx, Icons.auto_awesome_rounded, 'Copilot', const Color(0xFFB76DFF),
                () => context.push('/coach-copilot')),
              _toolTile(sheetCtx, Icons.calendar_view_week_rounded, 'Program AI', const Color(0xFFA855F7),
                () => context.push('/program-designer')),
              _toolTile(sheetCtx, Icons.sync_rounded, 'Adapt', const Color(0xFF6FFBBE),
                () => context.push('/continuous-coaching')),
              _toolTile(sheetCtx, Icons.rate_review_rounded, 'Reviews', const Color(0xFFFFD479),
                () => context.push('/weekly-review')),
              _toolTile(sheetCtx, Icons.library_books_rounded, 'Programs', const Color(0xFFA855F7),
                () => context.push('/program-builder')),
              _toolTile(sheetCtx, Icons.fitness_center_rounded, 'Exercises', const Color(0xFFB76DFF),
                () => context.push('/exercise-database')),
              _toolTile(sheetCtx, Icons.workspace_premium_rounded, 'My Plan', const Color(0xFFFFD479),
                () => context.push('/coach-plan')),
              _toolTile(sheetCtx, Icons.payments_rounded, 'Packages', const Color(0xFF6FFBBE),
                () => context.push('/coach-packages')),
              _toolTile(sheetCtx, Icons.account_balance_wallet_rounded, 'Payments', const Color(0xFF6FFBBE),
                () => context.push('/coach-payments')),
              _toolTile(sheetCtx, Icons.groups_rounded, 'Classes', const Color(0xFF60A5FA),
                () => context.push('/coach-classes')),
              _toolTile(sheetCtx, Icons.refresh_rounded, 'Refresh', const Color(0xFFADC6FF), () {
                ref.invalidate(coachClientsProvider);
                ref.invalidate(clientCheckinsProvider);
                ref.invalidate(clientWorkoutLogsProvider);
                ref.invalidate(coachSubmittedCheckinsProvider);
              }),
            ]),
        ]))),
    );
  }

  Widget _toolTile(BuildContext sheetCtx, IconData icon, String label, Color color, VoidCallback onTap) {
    return GestureDetector(
      onTap: () { Navigator.pop(sheetCtx); onTap(); },
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF08050F),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: _border)),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Container(
            width: 46, height: 46,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14)),
            child: Icon(icon, color: color, size: 22)),
          const SizedBox(height: 8),
          Text(label, style: const TextStyle(color: _white, fontSize: 12, fontWeight: FontWeight.w600)),
        ])),
    );
  }

  Widget _buildClientsTab(
    List<Map<String, dynamic>> clients,
    List<Map<String, dynamic>> checkins,
    List<Map<String, dynamic>> workouts, {
    required bool failed,
    required bool reading,
    // P0-FL-59f: the coach whose rows these are, captured as they are built: a
    // tap may be delivered before the next coach's frame is drawn.
    required String? owner,
  }) {
    // Client Intelligence metrics
    final highRisk = clients.where((c) => c['risk_level'] == 'high').length;
    final modRisk  = clients.where((c) => c['risk_level'] == 'moderate').length;
    final atRisk   = highRisk + modRisk;
    final missedCheckin = clients.where((c) {
      final uid = c['id'] as String;
      return !checkins.any((ch) => ch['user_id'] == uid);
    }).length;

    // AI Recommendations (rule-based from aggregate data)
    final aiRecs = _generateCoachRecs(clients, checkins, workouts);

    if (failed) {
      // NOT "No clients found". A coach whose roster read failed is being told
      // their clients have gone, which is both false and alarming. The line
      // follows the `Could not load [noun]` pattern this repository renders in
      // fifteen files; "Try again" is the package's own label.
      return _failedRead("Could not load your clients");
    }
    if (reading) return const Center(child: CircularProgressIndicator(color: _brand));
    if (clients.isEmpty) {
      return _EmptyState(
        icon: Icons.people_outline,
        message: "No clients found",
        sub: "Clients will appear here when they sign up");
    }
    return RefreshIndicator(
      color: _brand,
      backgroundColor: _card,
      onRefresh: () async {
        ref.invalidate(coachClientsProvider);
        ref.invalidate(clientCheckinsProvider);
        ref.invalidate(clientWorkoutLogsProvider);
      },
      child: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: clients.length + 1,
        itemBuilder: (_, i) {
          // ── Client Intelligence header (index 0) ──
          if (i == 0) {
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // ── FIT-032 · "Needs you today" ────────────────────────────
              // The board's triage surface, added ABOVE the roster rather
              // than replacing it: this screen carries a coach's only path
              // to invites and pending requests, which the board does not
              // draw, and removing a capability because a frame omits it is
              // the mistake OD-15 records.
              //
              // The two thresholds are stated HERE, at the call site, so the
              // choice is visible in the diff. Neither is the board's — it
              // shows `9 days` and `Sunday` as sample values, not rules —
              // and both are recorded as OD-21.
              // P0-FL-62c: drawn for the coach the rows were read for only.
              // `.when` drew the previous value while the next read was out,
              // so coach A's clients and their reasons could be up for coach
              // B. The failure below is B's own read's, never A's.
              _triageFor(_watchedUid(), ref.watch(coachTriageSignalsProvider))
                  .when(
                loading: () => const SizedBox.shrink(),
                // A failed read must not read as "nothing needs you". That
                // is F-15 on the screen F-15 was found on.
                error: (_, __) => const Padding(
                  padding: EdgeInsets.only(bottom: 18),
                  child: Text("Couldn't load what needs you today",
                      style: TextStyle(color: _muted, fontSize: 13)),
                ),
                data: (signals) => Padding(
                  padding: const EdgeInsets.only(bottom: 22),
                  child: NeedsYouToday(
                    clients: signals,
                    totalClients: clients.length,
                    inactivityDays: 9,
                    blockEndHorizonDays: 7,
                  ),
                ),
              ),
              // Section header
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(children: [
                  const Icon(Icons.auto_awesome, color: _brand, size: 14),
                  const SizedBox(width: 6),
                  const Text('CLIENT INTELLIGENCE',
                    style: TextStyle(color: _brand, fontSize: 11,
                      fontWeight: FontWeight.w700, letterSpacing: 1)),
                ])),
              // Metrics row — 5 chips: Total, At-Risk, High Risk, Missed Check-Ins, AI Recs
              Wrap(spacing: 6, runSpacing: 6, children: [
                _IntelChip('Total',        '${clients.length}',  Icons.people_outline,              _primary),
                _IntelChip('At-Risk',      '$atRisk',            Icons.report_problem_outlined,      _error),
                _IntelChip('High Risk',    '$highRisk',          Icons.health_and_safety_outlined,   const Color(0xFFFFB4AB)),
                _IntelChip('Missed CI',    '$missedCheckin',     Icons.event_busy_outlined,          _muted),
                _IntelChip('AI Recs',      '${aiRecs.length}',   Icons.auto_awesome,                _brand),
              ]),
              const SizedBox(height: 12),

              // High risk alert banner
              if (highRisk > 0)
                Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _error.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: _error.withValues(alpha: 0.3))),
                  child: Row(children: [
                    const Icon(Icons.warning_amber_rounded, color: _error, size: 18),
                    const SizedBox(width: 10),
                    Expanded(child: Text(
                      '$highRisk client${highRisk > 1 ? 's' : ''} flagged HIGH RISK — review PAR-Q before programming.',
                      style: const TextStyle(color: _error, fontSize: 12, fontWeight: FontWeight.w600))),
                  ])),

              // ── AI Coach signals (risk + adherence from the AI engine) ──
              // P0-FL-62c: drawn for the coach the rows were read for only.
              // `maybeWhen(data:)` drew a refresh's previous value, so coach
              // A's flagged clients (names, risk) were up for coach B until
              // B's answer landed. And a failure is said, not drawn as the
              // card's absence ("nothing flagged").
              _aiSignalsFor(_watchedUid(), ref.watch(coachAiSignalsProvider)).when(
                skipLoadingOnReload: true,
                loading: () => const SizedBox.shrink(),
                error: (e, _) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: SectionLoadFailure(
                    what: 'your AI coach signals',
                    error: e,
                    busy: ref.watch(coachAiSignalsProvider).isLoading,
                    onRetry: () => ref.invalidate(coachAiSignalsProvider),
                    accent: _primary,
                    textColor: _white,
                    mutedColor: _muted)),
                data: (sigs) {
                  final flagged = sigs.where((s) =>
                    ((s['churn_risk'] as num?) ?? 0) >= 50 ||
                    ((s['injury_risk'] as num?) ?? 0) >= 50).toList();
                  if (flagged.isEmpty) return const SizedBox.shrink();
                  return Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _card,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: _brand.withValues(alpha: 0.25))),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Row(children: [
                        Icon(Icons.health_and_safety_rounded, color: _brand, size: 13),
                        SizedBox(width: 6),
                        Text('AI COACH SIGNALS',
                          style: TextStyle(color: _brand, fontSize: 10, fontWeight: FontWeight.w800, letterSpacing: 1)),
                      ]),
                      const SizedBox(height: 8),
                      ...flagged.map((s) {
                        final churn = (s['churn_risk'] as num?)?.round() ?? 0;
                        final injury = (s['injury_risk'] as num?)?.round() ?? 0;
                        final w7 = (s['workouts_7d'] as num?)?.round() ?? 0;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Expanded(child: Text(s['client_name']?.toString() ?? 'Client',
                                style: const TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w700))),
                              if (churn >= 50) _riskPill('Drop-off $churn%', _error),
                              if (injury >= 50) ...[const SizedBox(width: 6), _riskPill('Injury $injury%', const Color(0xFFF59E0B))],
                            ]),
                            const SizedBox(height: 2),
                            Text('$w7 workout${w7 == 1 ? '' : 's'} this week'
                              '${s['risk_summary'] != null ? ' · ${s['risk_summary']}' : ''}',
                              style: const TextStyle(color: _muted, fontSize: 11, height: 1.3)),
                          ]));
                      }),
                    ]));
                }),

              // AI Recommendations list
              if (aiRecs.isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _brand.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: _brand.withValues(alpha: 0.2))),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      const Icon(Icons.auto_awesome, color: _brand, size: 13),
                      const SizedBox(width: 6),
                      const Text('AI RECOMMENDATIONS',
                        style: TextStyle(color: _brand, fontSize: 10,
                          fontWeight: FontWeight.w700, letterSpacing: 0.5)),
                    ]),
                    const SizedBox(height: 8),
                    ...aiRecs.map((rec) => Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        const Text('• ', style: TextStyle(color: _brand, fontSize: 12)),
                        Expanded(child: Text(rec,
                          style: const TextStyle(color: _white, fontSize: 12, height: 1.4))),
                      ]))),
                  ])),
                const SizedBox(height: 10),
              ],

              // Coach Success Metrics
              _CoachSuccessMetrics(clients: clients, checkins: checkins, workouts: workouts),
              const SizedBox(height: 10),

              const Divider(color: Color(0xFF1A1020)),
              const SizedBox(height: 4),
              const Text('ALL CLIENTS',
                style: TextStyle(color: _muted, fontSize: 10,
                  fontWeight: FontWeight.w700, letterSpacing: 1)),
              const SizedBox(height: 8),
            ]);
          }
          final client = clients[i - 1];
          final userId = client['id'] as String;
          final checkin = checkins.where((c) => c['user_id'] == userId).firstOrNull;
          final workoutCount = workouts.where((w) => w['user_id'] == userId).length;
          final hasCheckedIn = checkin != null;
          final energy = (checkin == null ? null : checkinEnergy(checkin))?.toInt() ?? 0;
          final stress = checkin?['stress_level'] as int? ?? 0;
          final needsAttention = hasCheckedIn && !reviewedByCoach(checkin) &&
              (energy <= 2 || stress >= 4);

          return GestureDetector(
            onTap: () {
              if (stoppedFor(owner ?? unknownOwner, 'CoachDashboard.openClient',
                  'open client')) {
                return;
              }
              final name = '${client['first_name'] ?? ''} ${client['last_name'] ?? ''}'.trim();
              Navigator.push(context, MaterialPageRoute(builder: (_) =>
                ClientDetailScreen(clientId: userId, clientName: name.isEmpty ? 'Client' : name,
                  owner: owner)));
            },
            child: Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _card,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: needsAttention
                  ? _error.withValues(alpha: 0.4)
                  : _border)),
            child: Column(children: [
              Row(children: [
                // Avatar
                Container(
                  width: 46, height: 46,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _brand.withValues(alpha: 0.15),
                    border: Border.all(color: _brand.withValues(alpha: 0.3))),
                  alignment: Alignment.center,
                  child: Text(
                    ((client['first_name'] as String? ?? 'C').isNotEmpty
                      ? client['first_name'] as String
                      : 'C')[0].toUpperCase(),
                    style: const TextStyle(color: _brand, fontSize: 18,
                      fontWeight: FontWeight.w800))),
                const SizedBox(width: 12),
                Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${client['first_name'] ?? ''} ${client['last_name'] ?? ''}'.trim().isEmpty ? 'Client' : '${client['first_name'] ?? ''} ${client['last_name'] ?? ''}'.trim(),
                      style: const TextStyle(color: _white, fontSize: 15,
                        fontWeight: FontWeight.w700)),
                    Text(client['email'] ?? '',
                      style: TextStyle(color: _muted.withValues(alpha: 0.5),
                        fontSize: 11)),
                  ])),
                // Status badges
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  if (needsAttention)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: _error.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: _error.withValues(alpha: 0.4))),
                      child: const Text("⚠️ Needs Attention",
                        style: TextStyle(color: _error, fontSize: 9,
                          fontWeight: FontWeight.w700)))
                  else if (hasCheckedIn)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: _tertiary.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: _tertiary.withValues(alpha: 0.3))),
                      child: const Text("✓ Checked In",
                        style: TextStyle(color: _tertiary, fontSize: 9,
                          fontWeight: FontWeight.w700)))
                  else
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: _border)),
                      child: Text("No check-in",
                        style: TextStyle(color: _muted.withValues(alpha: 0.5),
                          fontSize: 9, fontWeight: FontWeight.w600))),
                ]),
              ]),
              if (hasCheckedIn) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(12)),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _MiniStat("Mood",   "${checkin['mood'] ?? '-'}/5",    Icons.sentiment_satisfied_outlined, _primary),
                      _MiniStat("Energy", "${energy}/5",                      Icons.bolt,                         energy <= 2 ? _error : _tertiary),
                      _MiniStat("Stress", "${stress}/5",                      Icons.psychology_outlined,           stress >= 4 ? _error : _muted),
                      _MiniStat("Sleep",  "${checkinSleepHours(checkin) ?? '-'}h",Icons.bedtime_outlined,             _primary),
                      _MiniStat("Workouts","$workoutCount",                    Icons.fitness_center_outlined,      _brand),
                    ])),
              ],
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: GestureDetector(
                    onTap: () async {
                      final clientId  = client['id'] as String;
                      final clientFn  = client['first_name'] as String? ?? '';
                      final clientLn  = client['last_name'] as String? ?? '';
                      // P0-FL-59f: the conversation is opened as the coach whose
                      // roster this row is on ([owner]), or not at all.
                      bool left() => stoppedFor(owner ?? unknownOwner,
                          'CoachDashboard.message', 'open conversation');
                      if (left()) return;
                      final convId = await MessagingService()
                          .getOrCreateCoachClientConversation(clientId);
                      // `mounted`, not `context.mounted`: this closure captures
                      // the STATE's context, and for a State the lint wants the
                      // State's own liveness. The two are equivalent here —
                      // State.mounted is State.context.mounted — so this is the
                      // idiomatic spelling, not a suppression.
                      if (!mounted || left()) return;
                      ref.read(selectedConversationProvider.notifier).state = {
                        'id': convId,
                        'participant': {
                          'id': clientId,
                          'first_name': clientFn,
                          'last_name': clientLn,
                          'role': 'client',
                        },
                      };
                      context.go('/chat');
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: _brand.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: _brand.withValues(alpha: 0.3))),
                      alignment: Alignment.center,
                      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Icon(Icons.chat_bubble_outline, color: _brand, size: 14),
                        const SizedBox(width: 5),
                        Text("Message", style: TextStyle(color: _brand,
                          fontSize: 12, fontWeight: FontWeight.w600)),
                      ])))),
                const SizedBox(width: 8),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: _border)),
                    alignment: Alignment.center,
                    child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.bar_chart, color: _muted.withValues(alpha: 0.6), size: 14),
                      const SizedBox(width: 5),
                      Text("Progress", style: TextStyle(color: _muted.withValues(alpha: 0.6),
                        fontSize: 12, fontWeight: FontWeight.w600)),
                    ]))),
              ]),
            ])));
        }));
  }

  Widget _buildRequestsTab() {
    // P0-FL-59f: the rows and the failure of another coach are not this one's,
    // whatever state holds them.
    final uid = _watchedUid();
    final requestsAsync = heldFor(uid, ref.watch(pendingRequestsProvider));
    final invitesAsync = heldFor(uid, ref.watch(sentInvitesProvider));
    // P0-FL-2: a failed requests read used to replace the whole tab with the
    // raw exception string — no retry, and the Invite button gone with it. It
    // now keeps the tab's frame (Invite stays reachable) and states the
    // failure in place of the list, with a way to read it again.
    void retry() {
      ref.invalidate(pendingRequestsProvider);
      ref.invalidate(sentInvitesProvider);
    }
    // F2: each failed read is recorded once, when it settles into an error —
    // not on every rebuild that shows it. Nothing new reaches the screen.
    ref.listen(pendingRequestsProvider, (previous, next) {
      if (_settledFailure(previous, next)) {
        reportError('CoachDashboardScreen.pendingRequests', next.error!, next.stackTrace);
      }
    });
    ref.listen(sentInvitesProvider, (previous, next) {
      if (_settledFailure(previous, next)) {
        reportError('CoachDashboardScreen.sentInvites', next.error!, next.stackTrace);
      }
    });
    // P0-FL-59f: the coach whose requests these are, captured as their rows are
    // built: an answer is sent as them or not at all.
    final owner = ownerOfHeld(requestsAsync);
    return requestsAsync.when(
      loading: () => const Center(child: CircularProgressIndicator(color: _brand)),
      error: (_, __) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 80),
        children: [
          _inviteButton(uid),
          const SizedBox(height: 20),
          _RetryableFailure(
            message: "Couldn't load requests",
            sub: 'Check your connection and try again.',
            // U1: `when` keeps the error rendered during a refresh, so the
            // in-flight retry is read off the provider and shown on the button.
            busy: requestsAsync.isLoading,
            onRetry: retry),
        ],
      ),
      data: (requests) {
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 80),
          children: [
            _inviteButton(uid),
            const SizedBox(height: 20),

            // Pending requests section
            if (requests.isNotEmpty) ...[
              const Text('Pending Requests', style: TextStyle(color: _muted, fontSize: 11,
                fontWeight: FontWeight.w700, letterSpacing: 1.2)),
              const SizedBox(height: 8),
              ...requests.map((req) {
                final profile = req['profile'] as Map<String, dynamic>? ?? {};
                final name = '${profile['first_name'] ?? ''} ${profile['last_name'] ?? ''}'.trim();
                final goal = profile['fitness_goal'] as String? ?? '';
                // P0-FL-38 no longer requests goal/email, so this is '' today;
                // the branch stays until Q-H1 is decided. Not built when empty.
                final subtitle = goal.isEmpty ? profile['email'] as String? ?? '' : _goalLabel(goal);
                final msg = req['request_message'] as String?;
                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: _card,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: _brand.withValues(alpha: 0.3))),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Container(
                        width: 44, height: 44,
                        decoration: BoxDecoration(shape: BoxShape.circle, color: _brand.withValues(alpha: 0.15)),
                        alignment: Alignment.center,
                        child: Text(name.isNotEmpty ? name[0].toUpperCase() : 'C',
                          style: const TextStyle(color: _brand, fontSize: 18, fontWeight: FontWeight.w800))),
                      const SizedBox(width: 12),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(name.isEmpty ? 'New Client' : name,
                          style: const TextStyle(color: _white, fontSize: 15, fontWeight: FontWeight.w700)),
                        if (subtitle.isNotEmpty) Text(subtitle,
                          style: const TextStyle(color: _muted, fontSize: 12)),
                      ])),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: _tertiary.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: _tertiary.withValues(alpha: 0.3))),
                        child: const Text('Pending', style: TextStyle(color: _tertiary, fontSize: 10, fontWeight: FontWeight.w700))),
                    ]),
                    if (msg != null && msg.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.03),
                          borderRadius: BorderRadius.circular(10)),
                        child: Text('"$msg"', style: const TextStyle(color: _muted, fontSize: 13, fontStyle: FontStyle.italic))),
                    ],
                    const SizedBox(height: 12),
                    Row(children: [
                      Expanded(child: GestureDetector(
                        onTap: () => _declineRequest(req['id'] as String, req['client_id'] as String, owner),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            color: _error.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: _error.withValues(alpha: 0.3))),
                          alignment: Alignment.center,
                          child: const Text('Decline', style: TextStyle(color: _error, fontSize: 13, fontWeight: FontWeight.w700))))),
                      const SizedBox(width: 10),
                      Expanded(child: GestureDetector(
                        onTap: () => _approveRequest(req['id'] as String, req['client_id'] as String, owner),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(colors: [_brand, Color(0xFF6FFBBE)]),
                            borderRadius: BorderRadius.circular(10)),
                          alignment: Alignment.center,
                          child: const Text('Accept', style: TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w700))))),
                    ]),
                  ]),
                );
              }),
              const SizedBox(height: 8),
            ] else ...[
              Container(
                padding: const EdgeInsets.symmetric(vertical: 20),
                alignment: Alignment.center,
                child: const Text('No pending requests', style: TextStyle(color: _muted, fontSize: 14)),
              ),
            ],

            // Sent invites section. P0-FL-2: read through `.when` — a failed
            // or in-flight read was `valueOrNull ?? []`, i.e. "none sent".
            ...invitesAsync.when(
              loading: () => [
                Semantics(
                  label: 'Loading sent invites',
                  child: const Center(child: SizedBox(width: 20, height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: _brand)))),
              ],
              error: (_, __) => [
                const Text('SENT INVITES', style: TextStyle(color: _muted, fontSize: 11,
                  fontWeight: FontWeight.w700, letterSpacing: 1.2)),
                const SizedBox(height: 8),
                _RetryableFailure(
                  message: "Couldn't load sent invites",
                  busy: invitesAsync.isLoading,
                  onRetry: () => ref.invalidate(sentInvitesProvider)),
              ],
              data: (invites) => _sentInviteRows(invites),
            ),
          ],
        );
      },
    );
  }

  Widget _inviteButton(String? owner) => GestureDetector(
    onTap: () => _showInviteSheet(context, owner),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: _brand.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _brand.withValues(alpha: 0.3))),
      // U4: the label is Expanded (was Text + Spacer), so at a large text
      // scale it wraps instead of overflowing the row above the failure.
      child: const Row(children: [
        Icon(Icons.person_add_outlined, color: _brand, size: 18),
        SizedBox(width: 10),
        Expanded(child: Text('Invite Client by Email', style: TextStyle(color: _white, fontSize: 14, fontWeight: FontWeight.w600))),
        SizedBox(width: 8),
        Icon(Icons.arrow_forward_ios, color: _muted, size: 14),
      ]),
    ),
  );

  List<Widget> _sentInviteRows(List<Map<String, dynamic>> invites) => [
            if (invites.isNotEmpty) ...[
              const Text('SENT INVITES', style: TextStyle(color: _muted, fontSize: 11,
                fontWeight: FontWeight.w700, letterSpacing: 1.2)),
              const SizedBox(height: 8),
              ...invites.map((inv) {
                final email = inv['invitee_email'] as String? ?? '';
                final status = inv['status'] as String? ?? 'pending';
                final raw = inv['created_at'] as String?;
                final dt = raw != null ? DateTime.tryParse(raw)?.toLocal() : null;
                final age = dt != null ? DateTime.now().difference(dt) : Duration.zero;
                final ageStr = age.inDays > 0 ? '${age.inDays}d ago' : 'Today';
                final statusColor = status == 'accepted'
                    ? const Color(0xFF4ADE80)
                    : status == 'expired' ? _error : _tertiary;
                return Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: _card,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF2A2A3D))),
                  child: Row(children: [
                    Container(
                      width: 36, height: 36,
                      decoration: BoxDecoration(shape: BoxShape.circle,
                        color: statusColor.withValues(alpha: 0.1)),
                      child: Icon(Icons.email_outlined, color: statusColor, size: 18)),
                    const SizedBox(width: 12),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(email, style: const TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w600)),
                      Text('Sent $ageStr', style: const TextStyle(color: _muted, fontSize: 11)),
                    ])),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: statusColor.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(20)),
                      child: Text(
                        status[0].toUpperCase() + status.substring(1),
                        style: TextStyle(color: statusColor, fontSize: 10, fontWeight: FontWeight.w700))),
                  ]),
                );
              }),
            ],
          ];

  // N4: neither had a handler, so a failure escaped the button — no message,
  // no refresh, the request still showing as pending. The service now refuses
  // an answer that changed nothing, so the copy is the truth either way, and
  // the list is re-read so it shows what the server holds.
  //
  // P0-FL-59f: answered as [owner], the coach whose list the row was on, and
  // what came of it is said only to them. An owner nobody knows is not them.
  Future<void> _approveRequest(String relId, String clientId, String? owner) async {
    const origin = 'CoachDashboard._approveRequest';
    final asCoach = owner ?? unknownOwner;
    if (stoppedFor(asCoach, origin, 'accept request')) return;
    try {
      // P0-FL-62b: sent as [asCoach] at every step, never as whoever is
      // signed in when a step runs.
      await ref
          .read(coachRelServiceProvider)
          .approveRequest(relId, clientId, expectedUid: asCoach);
    } on AccountChangedError catch (e) {
      // Recorded by the service; nothing of it is for whoever is signed in
      // now. (Back as the same coach: their list is read again.) When the
      // update had already gone out, its outcome is recorded once as not
      // shown (P0-RM-1, C15-63b-03).
      if (e.sent) recordOutcomeNotShown(origin, 'accept request');
      if (mounted && isSignedIn(owner)) ref.invalidate(pendingRequestsProvider);
      return;
    } catch (e, s) {
      reportError(origin, e, s);
      // Never an AccountChangedError's text (P0-RM-1: fails closed).
      final said = refusalToSay(e,
          "Couldn't accept the request — check your connection and try again.");
      if (said != null && mounted && !accountLeft(owner)) {
        ref.invalidate(pendingRequestsProvider);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(said)));
      }
      return;
    }
    // Answered, then the account changed: the outcome, not a stop (P0-RM-1).
    if (!stillSignedIn(owner)) {
      recordOutcomeNotShown(origin, 'accept request');
      return;
    }
    if (!mounted) return;
    ref.invalidate(pendingRequestsProvider);
    ref.invalidate(coachClientsProvider);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Client accepted!'), backgroundColor: _brand));
  }

  Future<void> _declineRequest(String relId, String clientId, String? owner) async {
    const origin = 'CoachDashboard._declineRequest';
    final asCoach = owner ?? unknownOwner;
    if (stoppedFor(asCoach, origin, 'decline request')) return;
    try {
      // P0-FL-62b: sent as [asCoach] at every step, never as whoever is
      // signed in when a step runs.
      await ref
          .read(coachRelServiceProvider)
          .declineRequest(relId, clientId, expectedUid: asCoach);
    } on AccountChangedError catch (e) {
      // Recorded by the service; nothing of it is for whoever is signed in
      // now. (Back as the same coach: their list is read again.) When the
      // update had already gone out, its outcome is recorded once as not
      // shown (P0-RM-1, C15-63b-03).
      if (e.sent) recordOutcomeNotShown(origin, 'decline request');
      if (mounted && isSignedIn(owner)) ref.invalidate(pendingRequestsProvider);
      return;
    } catch (e, s) {
      reportError(origin, e, s);
      // Never an AccountChangedError's text (P0-RM-1: fails closed).
      final said = refusalToSay(e,
          "Couldn't decline the request — check your connection and try again.");
      if (said != null && mounted && !accountLeft(owner)) {
        ref.invalidate(pendingRequestsProvider);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(said)));
      }
      return;
    }
    // Answered, then the account changed: the outcome, not a stop (P0-RM-1).
    if (!stillSignedIn(owner)) {
      recordOutcomeNotShown(origin, 'decline request');
      return;
    }
    if (!mounted) return;
    ref.invalidate(pendingRequestsProvider);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Request declined'), backgroundColor: Color(0xFF333333)));
  }

  void _showInviteSheet(BuildContext context, String? owner) {
    // P0-FL-59f: the invite is the coach's whose button it was — opened and
    // typed by them, sent as them, or not sent. The sheet closes when the
    // account changes.
    if (stoppedFor(boundTo(owner), 'CoachDashboard.openInvite', 'open invite')) return;
    final emailCtrl = TextEditingController();
    bool sending = false;
    showModalBottomSheet(
      context: context,
      backgroundColor: _card,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => OpenedByAccount(owner: owner, child: StatefulBuilder(builder: (ctx, setSt) => Padding(
        padding: EdgeInsets.fromLTRB(20, 24, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Invite a Client', style: TextStyle(color: _white, fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          const Text("We'll send them an email with your invite link", style: TextStyle(color: _muted, fontSize: 13)),
          const SizedBox(height: 20),
          TextField(
            controller: emailCtrl,
            keyboardType: TextInputType.emailAddress,
            style: const TextStyle(color: _white),
            decoration: InputDecoration(
              hintText: 'client@email.com', hintStyle: const TextStyle(color: _muted),
              prefixIcon: const Icon(Icons.email_outlined, color: _muted),
              filled: true, fillColor: _bg,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _border)),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _border)),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _brand))),
          ),
          const SizedBox(height: 16),
          SizedBox(width: double.infinity, child: ElevatedButton(
            onPressed: sending ? null : () async {
              if (emailCtrl.text.isEmpty) return;
              if (stoppedFor(owner, 'CoachDashboard.sendInvite', 'send invite')) {
                emailCtrl.clear();
                return;
              }
              setSt(() => sending = true);
              final coachId = owner ?? '';
              final messenger = ScaffoldMessenger.of(context);
              try {
                await ref.read(coachRelServiceProvider).sendInvite(coachId, emailCtrl.text.trim());
              } catch (e) {
                // Said "Invite sent!" over a failed email, and a failed insert
                // escaped the button with the spinner still turning.
                reportError('CoachDashboard.sendInvite', e);
                if (!stillSignedIn(owner)) return;
                if (ctx.mounted) setSt(() => sending = false);
                messenger.showSnackBar(const SnackBar(
                    content: Text("Couldn't send the invite — check your connection and try again.")));
                return;
              }
              if (stoppedFor(owner, 'CoachDashboard.sendInvite', 'report sent invite')) return;
              ref.invalidate(sentInvitesProvider);
              if (ctx.mounted) {
                Navigator.pop(ctx);
                messenger.showSnackBar(
                  const SnackBar(content: Text('Invite sent!'), backgroundColor: _brand));
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: _brand, foregroundColor: _white,
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
            child: sending
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: _white, strokeWidth: 2))
              : const Text('Send Invite', style: TextStyle(fontWeight: FontWeight.w700)),
          )),
        ]),
      ))),
    );
  }

  String _goalLabel(String g) => {
    'fat_loss': 'Fat Loss',
    'muscle_building': 'Muscle Building',
    'general_fitness': 'General Fitness',
    'improve_energy': 'Improve Energy',
    'event_prep': 'Event Prep',
  }[g] ?? g;

  Widget _buildLeaderboardTab() {
    final uid = _watchedUid();
    final leaderAsync = heldFor(uid, ref.watch(coachLeaderboardProvider));
    // P0-FL-5: a failed read used to print the raw exception under "Error
    // loading leaderboard", with no way to read it again. The exception is
    // recorded once when the read settles into a failure; the screen says it
    // in plain words and offers a retry.
    ref.listen(coachLeaderboardProvider, (previous, next) {
      if (_settledFailure(previous, next)) {
        reportError('CoachDashboardScreen.leaderboard', next.error!, next.stackTrace);
      }
    });
    return leaderAsync.when(
      loading: () => const Center(child: CircularProgressIndicator(color: _brand)),
      error: (_, __) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: _RetryableFailure(
            message: "Couldn't load the leaderboard",
            sub: 'Check your connection and try again.',
            busy: leaderAsync.isLoading,
            onRetry: () => ref.invalidate(coachLeaderboardProvider)))),
      data: (entries) {
        if (entries.isEmpty) return _EmptyState(
          icon: Icons.leaderboard_outlined,
          message: 'No scores yet today',
          sub: 'Client scores update as they complete workouts, nutrition, and habits');
        // AI risk: flag clients scoring < 40 today
        final atRisk = entries.where((e) => (e['total_score'] as int? ?? 100) < 40).toList();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (atRisk.isNotEmpty) Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFFFB4AB).withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFFFB4AB).withValues(alpha: 0.4))),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Row(children: [
                  Icon(Icons.warning_amber_rounded, color: Color(0xFFFFB4AB), size: 16),
                  SizedBox(width: 6),
                  Text('AI Risk Alert', style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 13, fontWeight: FontWeight.w700)),
                ]),
                const SizedBox(height: 6),
                Text('${atRisk.length} client${atRisk.length > 1 ? 's' : ''} scored under 40 pts today. Consider reaching out.',
                  style: const TextStyle(color: _muted, fontSize: 12)),
                const SizedBox(height: 8),
                ...atRisk.map((e) {
                  final p = e['profile'] as Map<String, dynamic>? ?? {};
                  final n = '${p['first_name'] ?? ''} ${p['last_name'] ?? ''}'.trim();
                  // P0-FL-41: a client whose profile did not come back is
                  // "Client" here too, as in their row — not a blank.
                  return Text('• ${n.isEmpty ? 'Client' : n} — ${e['total_score'] ?? 0} pts', style: const TextStyle(color: _white, fontSize: 12));
                }),
              ]),
            ),
            ...entries.asMap().entries.map((entry) {
              final i = entry.key;
              final e = entry.value;
              final profile = e['profile'] as Map<String, dynamic>? ?? {};
              final name = '${profile['first_name'] ?? ''} ${profile['last_name'] ?? ''}'.trim();
              final total = e['total_score'] as int? ?? 0;
              final isAtRisk = total < 40;
              final medal = i == 0 ? '🥇' : i == 1 ? '🥈' : i == 2 ? '🥉' : '${i+1}';
              return Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: isAtRisk ? const Color(0xFFFFB4AB).withValues(alpha: 0.05)
                      : i < 3 ? _brand.withValues(alpha: 0.07) : _card,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: isAtRisk ? const Color(0xFFFFB4AB).withValues(alpha: 0.3)
                      : i < 3 ? _brand.withValues(alpha: 0.2) : _border)),
                child: Row(children: [
                  Text(medal, style: const TextStyle(fontSize: 20)),
                  const SizedBox(width: 12),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(name.isEmpty ? 'Client' : name,
                      style: const TextStyle(color: _white, fontSize: 14, fontWeight: FontWeight.w600)),
                    if (isAtRisk) const Text('⚠️ Needs attention', style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 11)),
                  ])),
                  Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Text('$total pts', style: TextStyle(
                      color: isAtRisk ? const Color(0xFFFFB4AB) : i < 3 ? _tertiary : _primary,
                      fontSize: 16, fontWeight: FontWeight.w800)),
                    Text('W:${e['workout_points'] ?? 0} N:${e['nutrition_points'] ?? 0} H:${e['habits_points'] ?? 0}',
                      style: const TextStyle(color: _muted, fontSize: 10)),
                  ]),
                ]),
              );
            }),
          ],
        );
      },
    );
  }

  /// A failed read, with the retry its line promises. `_EmptyState` alone is
  /// not scrollable, so "Pull to refresh" over it did nothing.
  Widget _failedRead(String message) => RefreshIndicator(
    color: _brand,
    backgroundColor: _card,
    onRefresh: () async {
      ref.invalidate(coachClientsProvider);
      ref.invalidate(clientCheckinsProvider);
      ref.invalidate(clientWorkoutLogsProvider);
    },
    child: LayoutBuilder(builder: (_, box) => SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      child: SizedBox(
        height: box.maxHeight,
        child: _EmptyState(
          icon: Icons.cloud_off_rounded,
          message: message,
          sub: "Pull to refresh to try again")))));

  Widget _buildCheckinsTab(
    List<Map<String, dynamic>> checkins,
    List<Map<String, dynamic>> clients, {
    required bool failed,
    required bool reading,
  }) {
    // F-15 on this tab: a failed read is not "no check-ins".
    if (failed) return _failedRead("Could not load check-ins");
    if (reading) return const Center(child: CircularProgressIndicator(color: _brand));
    if (checkins.isEmpty) {
      return _EmptyState(
        icon: Icons.check_circle_outline,
        message: "No check-ins today",
        sub: "Client check-ins will appear here");
    }
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: checkins.length,
      itemBuilder: (_, i) {
        final c = checkins[i];
        final userId = c['user_id'] as String;
        final client = clients.where((cl) => cl['id'] == userId).firstOrNull;
        final fn = client?['first_name'] ?? ''; final ln = client?['last_name'] ?? ''; final name = '$fn $ln'.trim().isEmpty ? 'Client' : '$fn $ln'.trim();
        final energy = checkinEnergy(c)?.toInt() ?? 0;
        final stress = c['stress_level'] as int? ?? 0;
        final needsAttention = !reviewedByCoach(c) && (energy <= 2 || stress >= 4);

        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _card,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: needsAttention ? _error.withValues(alpha: 0.4) : _border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                width: 36, height: 36,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: needsAttention
                    ? _error.withValues(alpha: 0.15)
                    : _brand.withValues(alpha: 0.15)),
                alignment: Alignment.center,
                child: Text(name[0].toUpperCase(),
                  style: TextStyle(
                    color: needsAttention ? _error : _brand,
                    fontSize: 15, fontWeight: FontWeight.w800))),
              const SizedBox(width: 10),
              Expanded(child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name, style: const TextStyle(color: _white,
                    fontSize: 14, fontWeight: FontWeight.w600)),
                  if (needsAttention)
                    Text("⚠️ Needs coach attention",
                      style: TextStyle(color: _error, fontSize: 11)),
                ])),
              if (c['notes'] != null && (c['notes'] as String).isNotEmpty)
                Icon(Icons.chat_bubble_outline,
                  color: _primary.withValues(alpha: 0.5), size: 16),
            ]),
            const SizedBox(height: 10),
            Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
              _MiniStat("Mood",   "${c['mood'] ?? '-'}/5",          Icons.sentiment_satisfied_outlined, _primary),
              _MiniStat("Energy", "${energy}/5",                     Icons.bolt,     energy <= 2 ? _error : _tertiary),
              _MiniStat("Stress", "${stress}/5",                     Icons.psychology_outlined, stress >= 4 ? _error : _muted),
              _MiniStat("Sleep",  "${checkinSleepHours(c) ?? '-'}h",    Icons.bedtime_outlined,    _primary),
            ]),
            if (c['notes'] != null && (c['notes'] as String).isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.04),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: _border)),
                child: Text('"${c['notes']}"',
                  style: TextStyle(color: _muted.withValues(alpha: 0.7),
                    fontSize: 12, fontStyle: FontStyle.italic))),
            ],
          ]));
      });
  }

  Widget _buildWorkoutsTab(
    List<Map<String, dynamic>> workouts,
    List<Map<String, dynamic>> clients, {
    required bool failed,
    required bool reading,
  }) {
    // F-15 on this tab: a failed read is not "no workouts".
    if (failed) return _failedRead("Could not load workouts");
    if (reading) return const Center(child: CircularProgressIndicator(color: _brand));
    if (workouts.isEmpty) {
      return _EmptyState(
        icon: Icons.fitness_center_outlined,
        message: "No workouts this week",
        sub: "Client workouts will appear here");
    }
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: workouts.length,
      itemBuilder: (_, i) {
        final w = workouts[i];
        final userId = w['user_id'] as String;
        final client = clients.where((cl) => cl['id'] == userId).firstOrNull;
        final fn = client?['first_name'] ?? ''; final ln = client?['last_name'] ?? ''; final name = '$fn $ln'.trim().isEmpty ? 'Client' : '$fn $ln'.trim();
        final dt = w['completed_at'] != null
          ? DateTime.parse(w['completed_at']).toLocal()
          : DateTime.now();
        final timeAgo = DateTime.now().difference(dt);
        final timeStr = timeAgo.inHours < 1
          ? "${timeAgo.inMinutes}m ago"
          : timeAgo.inHours < 24
            ? "${timeAgo.inHours}h ago"
            : "${timeAgo.inDays}d ago";

        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _card,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: _border)),
          child: Row(children: [
            Container(
              width: 42, height: 42,
              decoration: BoxDecoration(
                color: _brand.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12)),
              alignment: Alignment.center,
              child: Text(name[0].toUpperCase(),
                style: const TextStyle(color: _brand, fontSize: 16,
                  fontWeight: FontWeight.w800))),
            const SizedBox(width: 12),
            Expanded(child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: const TextStyle(color: _white,
                  fontSize: 14, fontWeight: FontWeight.w600)),
                Text(w['workout_title'] ?? 'Workout',
                  style: TextStyle(color: _muted.withValues(alpha: 0.5), fontSize: 12)),
              ])),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(timeStr,
                style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 11)),
              const SizedBox(height: 2),
              Row(children: [
                Icon(Icons.timer_outlined, color: _brand, size: 12),
                const SizedBox(width: 3),
                Text("${w['duration_minutes'] ?? 0}min",
                  style: TextStyle(color: _brand, fontSize: 11,
                    fontWeight: FontWeight.w600)),
              ]),
            ]),
          ]));
      });
  }
}

// ── AI Recommendation Generator ───────────────────────────────────────────────
@visibleForTesting
List<String> generateCoachRecs(
  List<Map<String, dynamic>> clients,
  List<Map<String, dynamic>> checkins,
  List<Map<String, dynamic>> workouts,
) => _generateCoachRecs(clients, checkins, workouts);

List<String> _generateCoachRecs(
  List<Map<String, dynamic>> clients,
  List<Map<String, dynamic>> checkins,
  List<Map<String, dynamic>> workouts,
) {
  final recs = <String>[];
  final total = clients.length;
  if (total == 0) return recs;

  final highRisk = clients.where((c) => c['risk_level'] == 'high').length;
  // `coach_guided` is the stored value (007's CHECK); 'coached' never matched.
  final noProgram = clients.where((c) => c['program_name'] == null && c['coaching_mode'] == 'coach_guided').length;
  final missedCI  = clients.where((c) {
    final uid = c['id'] as String;
    return !checkins.any((ch) => ch['user_id'] == uid);
  }).length;
  // 1–5, as asked (checkin_columns.dart): `>= 7` could never be met.
  final highStress = checkins.where((c) => isHighStress(c['stress_level'] as num?)).length;
  final lowEnergy  = checkins.where((c) => (checkinEnergy(c) ?? 10) <= 2).length;
  final programRate = clients.where((c) => c['program_name'] != null).length / total * 100;

  if (highRisk > 0) recs.add('$highRisk client${highRisk > 1 ? 's' : ''} are HIGH RISK — review PAR-Q and get medical clearance before programming.');
  if (missedCI > 0) recs.add('$missedCI client${missedCI > 1 ? 's' : ''} have not submitted a check-in — send a follow-up message.');
  if (noProgram > 0) recs.add('$noProgram coached client${noProgram > 1 ? 's' : ''} still unassigned a program — assign one to improve engagement.');
  if (highStress > 1) recs.add('$highStress clients showing high stress this week — consider scheduling a deload or recovery focus.');
  if (lowEnergy > 1) recs.add('$lowEnergy clients reporting low energy — check nutrition targets and sleep habits.');
  if (programRate < 50 && total >= 3) recs.add('Only ${programRate.toStringAsFixed(0)}% of clients have a program assigned — increase to improve compliance scores.');
  if (workouts.isEmpty && total > 0) recs.add('No client workouts logged this week — check in on motivation and adherence.');

  return recs.take(5).toList();
}

// ── Coach Success Metrics ─────────────────────────────────────────────────────
class _CoachSuccessMetrics extends StatelessWidget {
  final List<Map<String, dynamic>> clients;
  final List<Map<String, dynamic>> checkins;
  final List<Map<String, dynamic>> workouts;
  const _CoachSuccessMetrics({
    required this.clients,
    required this.checkins,
    required this.workouts,
  });

  @override
  Widget build(BuildContext context) {
    final total = clients.length;
    if (total == 0) return const SizedBox.shrink();

    final checkedIn   = checkins.map((c) => c['user_id']).toSet().length;
    final ciRate      = total > 0 ? (checkedIn / total * 100).toStringAsFixed(0) : '0';
    final programmed  = clients.where((c) => c['program_name'] != null).length;
    final progRate    = total > 0 ? (programmed / total * 100).toStringAsFixed(0) : '0';
    final avgEnergy   = checkins.isEmpty ? 0.0
        : checkins.map((c) => checkinEnergy(c)?.toDouble() ?? 0).reduce((a, b) => a + b) / checkins.length;
    final retainedClients = clients.where((c) {
      final created = DateTime.tryParse(c['created_at'] as String? ?? '');
      return created != null && DateTime.now().difference(created).inDays >= 30;
    }).length;
    final retentionRate = total > 0 ? (retainedClients / total * 100).toStringAsFixed(0) : '0';

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.bar_chart_outlined, color: _brand, size: 13),
          const SizedBox(width: 6),
          const Text('COACH SUCCESS METRICS',
            style: TextStyle(color: _brand, fontSize: 10,
              fontWeight: FontWeight.w700, letterSpacing: 0.5)),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          _MetricCell('Check-In Rate', '$ciRate%',
            int.tryParse(ciRate) != null && int.parse(ciRate) >= 70 ? _tertiary : _error),
          _MetricCell('Program Rate', '$progRate%',
            int.tryParse(progRate) != null && int.parse(progRate) >= 70 ? _tertiary : _error),
          _MetricCell('Avg Energy', avgEnergy.toStringAsFixed(1),
            // Energy is 1–5: green needed 6 and could never be shown.
            avgEnergy >= 4 ? _tertiary : avgEnergy >= 3 ? const Color(0xFFFFD060) : _error),
          _MetricCell('Retention', '$retentionRate%',
            int.tryParse(retentionRate) != null && int.parse(retentionRate) >= 80 ? _tertiary : _error),
        ]),
      ]));
  }
}

class _MetricCell extends StatelessWidget {
  final String label, value;
  final Color color;
  const _MetricCell(this.label, this.value, this.color);
  @override
  Widget build(BuildContext context) => Expanded(
    child: Column(children: [
      Text(value, style: TextStyle(color: color, fontSize: 18, fontWeight: FontWeight.w800)),
      const SizedBox(height: 2),
      Text(label, style: const TextStyle(color: _muted, fontSize: 9,
        fontWeight: FontWeight.w500), textAlign: TextAlign.center),
    ]));
}

// ── Widgets ───────────────────────────────────────────────────────────────────
class _IntelChip extends StatelessWidget {
  final String label, value;
  final IconData icon;
  final Color color;
  const _IntelChip(this.label, this.value, this.icon, this.color);

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: color.withValues(alpha: 0.2))),
    child: Column(children: [
      Icon(icon, color: color, size: 14),
      const SizedBox(height: 3),
      Text(value, style: TextStyle(color: color, fontSize: 14, fontWeight: FontWeight.w800)),
      Text(label, style: const TextStyle(color: _muted, fontSize: 8, fontWeight: FontWeight.w500)),
    ]));
}

class _SummaryChip extends StatelessWidget {
  final IconData icon;
  final String label, value;
  final Color color;
  const _SummaryChip({required this.icon, required this.label,
    required this.value, required this.color});

  @override
  Widget build(BuildContext context) => Expanded(
    child: Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: 0.12), _card]),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.25))),
      child: Column(children: [
        Icon(icon, color: color, size: 18),
        const SizedBox(height: 5),
        Text(value, style: TextStyle(color: color, fontSize: 18,
          fontWeight: FontWeight.w800)),
        const SizedBox(height: 1),
        Text(label, style: TextStyle(color: _muted.withValues(alpha: 0.7),
          fontSize: 9, fontWeight: FontWeight.w600)),
      ])));
}

class _MiniStat extends StatelessWidget {
  final String label, value;
  final IconData icon;
  final Color color;
  const _MiniStat(this.label, this.value, this.icon, this.color);

  @override
  Widget build(BuildContext context) => Column(children: [
    Icon(icon, color: color, size: 14),
    const SizedBox(height: 3),
    Text(value, style: TextStyle(color: color, fontSize: 13,
      fontWeight: FontWeight.w700)),
    Text(label, style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 9)),
  ]);
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String message, sub;
  const _EmptyState({required this.icon, required this.message, required this.sub});

  @override
  Widget build(BuildContext context) => Center(
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, color: _brand.withValues(alpha: 0.3), size: 48),
      const SizedBox(height: 12),
      Text(message, style: const TextStyle(color: _white, fontSize: 16,
        fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      Text(sub, style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 13)),
    ]));
}

/// P0-FL-2 · a failed read stated in plain words with a way to read it again.
/// The "Couldn't load … / Try again" pattern from the booking screen; the
/// exception itself goes nowhere near the screen. A live region so a screen
/// reader announces the failure when it appears.
class _RetryableFailure extends StatelessWidget {
  final String message;
  final String? sub;
  final VoidCallback onRetry;
  /// A retry is in flight: the button is disabled and shows progress in place
  /// of its icon (U1), so a second failure reads as an answer, not a dead tap.
  final bool busy;
  const _RetryableFailure({required this.message, this.sub, required this.onRetry, this.busy = false});

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    container: true,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.cloud_off_rounded, color: _brand.withValues(alpha: 0.3), size: 36),
        const SizedBox(height: 10),
        Text(message, textAlign: TextAlign.center,
          style: const TextStyle(color: _white, fontSize: 15, fontWeight: FontWeight.w600)),
        if (sub != null) ...[
          const SizedBox(height: 6),
          Text(sub!, textAlign: TextAlign.center,
            // U5: 0.8 keeps the helper copy above 4.5:1 on the dark ground.
            style: TextStyle(color: _muted.withValues(alpha: 0.8), fontSize: 13)),
        ],
        const SizedBox(height: 8),
        TextButton.icon(
          onPressed: busy ? null : onRetry,
          icon: busy
              ? Semantics(
                  label: 'Retrying',
                  child: const SizedBox(width: 16, height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: _primary)))
              : const Icon(Icons.refresh_rounded, color: _primary, size: 18),
          label: Text('Try again',
            style: TextStyle(
              color: busy ? _primary.withValues(alpha: 0.6) : _primary,
              fontSize: 14, fontWeight: FontWeight.w600))),
      ])));
}

/// F2 · a read has just settled into a failure: an error that is no longer
/// loading, arriving from a state that was loading or held no error. A
/// rebuild that merely re-shows the same failure does not qualify.
bool _settledFailure(AsyncValue<Object?>? previous, AsyncValue<Object?> next) =>
    next.hasError &&
    !next.isLoading &&
    (previous == null || previous.isLoading || !previous.hasError);

/// One of the sheet's writes. A typedef, not an inline `Function()` type: the
/// ERR-G1 guard reads bool/int/double future declarations with a regex that
/// cannot see past nested parentheses in the parameter list.
typedef _SheetWrite = Future<void> Function();

/// A notifications write the server answered with no changed row
/// (P0-FL-39). Its own type, so Mark all read can tell "nothing changed"
/// (another device may have read them first) from a write that failed.
class _NoRowChanged implements Exception {
  const _NoRowChanged();
  @override
  String toString() => 'notifications write matched no row';
}

void _expectRows(Object? rows) {
  if (rows is! List || rows.isEmpty) throw const _NoRowChanged();
}

// ── Notifications Sheet ───────────────────────────────────────────────────────
class _NotificationsSheet extends ConsumerStatefulWidget {
  /// Each throws when the write failed or changed no row (P0-FL-39).
  final Future<void> Function(String id) onMarkRead;
  final Future<void> Function() onMarkAllRead;
  final Future<void> Function(String id) onDelete;
  final Future<void> Function() onClearAll;
  const _NotificationsSheet({
    required this.onMarkRead, required this.onMarkAllRead,
    required this.onDelete, required this.onClearAll,
  });

  @override
  ConsumerState<_NotificationsSheet> createState() => _NotificationsSheetState();
}

class _NotificationsSheetState extends ConsumerState<_NotificationsSheet> {
  /// Writes in flight, by key (`all-read`, `clear`, `read:ID`, `delete:ID`):
  /// a second tap does nothing (no double fire).
  final Set<String> _busy = {};

  /// Rows the server confirmed deleted, hidden until the live list drops
  /// them (a swiped-away Dismissible must leave the tree at once).
  final Set<String> _deleted = {};

  /// The last failed write, said INSIDE the sheet: a page SnackBar sits under
  /// the modal and would never be seen. Cleared by Dismiss, by a later write
  /// that succeeds, or by new data from the live list (UX-2).
  String? _failure;

  /// [_failure] is the "nothing changed, refreshing" note (UX-3), not a
  /// failure: drawn neutral, and NOT cleared by the refresh it announces.
  bool _failureIsInfo = false;

  /// The coach whose notifications this sheet showed first (P0-FL-59f). It is
  /// theirs: nothing is written from it as anyone else, and it closes when the
  /// account changes. Null until marked rows have arrived.
  String? _owner;
  bool _closing = false;

  void _closeForOwner() {
    if (_closing) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route == null || !route.isActive || route.isFirst) return;
      Navigator.of(context)
        ..popUntil((r) => r == route)
        ..pop();
    });
  }

  /// Runs one write. True only when the server confirmed it; otherwise the
  /// failure is reported and said here, and the list keeps showing what is
  /// stored (nothing was changed locally). [onNoRow], when given, is said
  /// instead of a failure for a 0-row answer, and the list is re-read.
  Future<bool> _run(String key, String origin, String what,
      _SheetWrite write, {String? onNoRow}) async {
    if (_busy.contains(key)) return false;
    if (accountLeft(_owner)) {
      reportError('CoachNotificationsSheet.$origin',
          StateError('$what: the signed-in account changed'));
      return false;
    }
    setState(() => _busy.add(key));
    try {
      await write();
      if (_owner != null &&
          stoppedFor(_owner, 'CoachNotificationsSheet.$origin', 'report $what')) {
        return false;
      }
      // Swiped away meanwhile: done, and nobody is here to show it to.
      if (!mounted) return false;
      setState(() { _busy.remove(key); _failure = null; });
      return true;
    } catch (e, st) {
      // A 0-row write is recorded either way: it is still a write that
      // changed nothing.
      reportError('CoachNotificationsSheet.$origin', e, st);
      final noRow = onNoRow != null && e is _NoRowChanged;
      if (mounted && !accountLeft(_owner)) {
        setState(() {
          _busy.remove(key);
          _failureIsInfo = noRow;
          _failure = noRow
              ? onNoRow
              : "Couldn't $what — ${isNetworkFailure(e)
                  ? 'check your connection and try again.'
                  : 'try again in a moment. If it keeps happening, contact support.'}";
        });
        // Re-read, so what the server holds is what the sheet shows.
        if (noRow) ref.invalidate(coachNotificationsProvider);
      }
      return false;
    }
  }

  Future<void> _markRead(String id) async {
    if (await _run('read:$id', 'markRead', 'mark this notification as read',
        () => widget.onMarkRead(id))) {
      ref.invalidate(coachNotificationsProvider);
    }
  }

  /// UX-3 · 0 rows is not always a failure here — another device may have
  /// marked them read first — so it is said as "nothing changed" and the
  /// list is re-read; never as done, never as "Couldn't".
  Future<void> _markAllRead() async {
    if (await _run('all-read', 'markAllRead', 'mark your notifications as read',
        widget.onMarkAllRead,
        onNoRow: 'Nothing was marked read — your list may have changed. '
            'Refreshing it now.')) {
      ref.invalidate(coachNotificationsProvider);
    }
  }

  Future<void> _clearAll() async {
    if (await _run('clear', 'clearAll', 'clear your notifications',
        widget.onClearAll)) {
      ref.invalidate(coachNotificationsProvider);
    }
  }

  /// A header action (UX-1): a >= 44x44 target, a button with an enabled
  /// state, disabled and dimmed while its write is in flight (no double
  /// fire).
  Widget _sheetAction(String label, Color color,
          {required bool busy, required VoidCallback onTap}) =>
      MergeSemantics(child: Semantics(
        button: true,
        enabled: !busy,
        child: TextButton(
          onPressed: busy ? null : onTap,
          style: TextButton.styleFrom(
            foregroundColor: color,
            disabledForegroundColor: color.withValues(alpha: 0.4),
            minimumSize: const Size(44, 44),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.padded),
          child: Text(label, style: const TextStyle(
            fontSize: 13, fontWeight: FontWeight.w600)))));

  /// The swipe is let through only once the server confirmed the delete; a
  /// refused or failed one springs the row back into place.
  Future<bool> _confirmDelete(String id) => _run('delete:$id', 'delete',
      'delete this notification', () => widget.onDelete(id));

  String _timeAgo(String? isoDate) {
    if (isoDate == null) return '';
    final dt = DateTime.tryParse(isoDate);
    if (dt == null) return '';
    final diff = DateTime.now().difference(dt.toLocal());
    if (diff.inMinutes < 1) return 'Just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    return '${diff.inDays}d ago';
  }

  @override
  Widget build(BuildContext context) {
    // P0-FL-14 · a failed read is said, never shown as "No notifications
    // yet"; the first read in flight is a spinner, not "none" either. The
    // error wins over a stale list: the list is no longer live.
    // UX-2 · a failure notice speaks of the list as it was; new data from the
    // live list retires it. The "refreshing" note is kept: it announces that
    // very refresh.
    ref.listen(coachNotificationsProvider, (_, next) {
      if (_failure != null && !_failureIsInfo && next is AsyncData) {
        setState(() => _failure = null);
      }
    });
    // P0-FL-59f: rows, or a failure, of another coach's read are not this
    // sheet's to show, and the sheet of a coach who left closes.
    final uid = hasAuthClient
        ? ref.watch(currentUserProvider.select((u) => u?.id))
        : null;
    final async = heldFor(uid, ref.watch(coachNotificationsProvider));
    _owner ??= ownerOfHeld(async);
    if (_owner != null && _owner != uid) {
      _closeForOwner();
      return const SizedBox.shrink();
    }
    final failed = async.hasError;
    final loaded = !failed && async.hasValue;
    final notifs = loaded
        ? async.requireValue.where((n) => !_deleted.contains(n['id'])).toList()
        : const <Map<String, dynamic>>[];
    final unread = notifs.where((n) => n['read'] == false).length;
    final bottom = MediaQuery.of(context).padding.bottom;

    return DraggableScrollableSheet(
      initialChildSize: 0.65,
      minChildSize: 0.4,
      maxChildSize: 0.92,
      expand: false,
      builder: (_, ctrl) => Container(
        decoration: const BoxDecoration(
          color: Color(0xFF0E0B16),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        child: Column(children: [
          // Handle
          Container(
            margin: const EdgeInsets.only(top: 12, bottom: 4),
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: const Color(0xFF3A2A50),
              borderRadius: BorderRadius.circular(2))),

          // Header. A Wrap, so on a narrow phone (or large text) the actions
          // drop under the title instead of overflowing (UX-1).
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 12, 0),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const Flexible(child: Text('Notifications',
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: _white, fontSize: 20,
                      fontWeight: FontWeight.w700))),
                  if (unread > 0) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: _error.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: _error.withValues(alpha: 0.3))),
                      child: Text('$unread new',
                        style: const TextStyle(color: _error, fontSize: 11,
                          fontWeight: FontWeight.w700))),
                  ],
                ]),
                // A Wrap too: at large text sizes the two actions alone are
                // wider than a narrow phone.
                Wrap(children: [
                  if (unread > 0)
                    _sheetAction('Mark all read', _brand,
                        busy: _busy.contains('all-read'), onTap: _markAllRead),
                  if (notifs.isNotEmpty)
                    _sheetAction('Clear all', _error,
                        busy: _busy.contains('clear'), onTap: _clearAll),
                ]),
              ])),
          const SizedBox(height: 8),
          // P0-FL-39 · a failed write is said here, in the sheet, as a live
          // region; the list below still shows what the server holds.
          if (_failure != null)
            Semantics(
              liveRegion: true,
              container: true,
              child: Container(
                key: const ValueKey('coach-notifications-write-failure'),
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
                decoration: BoxDecoration(
                  color: (_failureIsInfo ? _brand : _error)
                      .withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: (_failureIsInfo ? _brand : _error)
                      .withValues(alpha: 0.35))),
                child: Row(children: [
                  Expanded(child: Text(_failure!,
                    maxLines: 4, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: _white, fontSize: 13,
                      height: 1.4))),
                  // UX-2 · the notice can be put away; 44 px, labelled.
                  IconButton(
                    onPressed: () => setState(() => _failure = null),
                    tooltip: 'Dismiss',
                    constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                    icon: const Icon(Icons.close, color: _muted, size: 18)),
                ]))),
          const Divider(color: Color(0xFF1A1020), height: 1),

          // List
          Expanded(
            child: failed
              ? Center(child: SingleChildScrollView(
                  controller: ctrl,
                  padding: const EdgeInsets.all(24),
                  child: _RetryableFailure(
                    message: "Couldn't load your notifications",
                    sub: isNetworkFailure(async.error)
                        ? 'Check your connection and try again.'
                        : 'Try again in a moment. If it keeps happening, '
                            'contact support.',
                    // Busy while the re-subscription is in flight: no double fire.
                    busy: async.isLoading,
                    onRetry: () => ref.invalidate(coachNotificationsProvider))))
              : !loaded
              ? Center(child: Semantics(
                  label: 'Loading notifications',
                  child: const CircularProgressIndicator(color: _brand)))
              : notifs.isEmpty
              ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.notifications_none, color: _brand.withValues(alpha: 0.3), size: 48),
                  const SizedBox(height: 12),
                  const Text('No notifications yet',
                    style: TextStyle(color: _white, fontSize: 16,
                      fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Text('New client sign-ups will appear here',
                    style: TextStyle(color: _muted.withValues(alpha: 0.5), fontSize: 13)),
                ]))
              : ListView.separated(
                  controller: ctrl,
                  padding: EdgeInsets.fromLTRB(0, 8, 0, bottom + 20),
                  itemCount: notifs.length,
                  separatorBuilder: (_, __) => const Divider(
                    color: Color(0xFF1A1020), height: 1, indent: 72),
                  itemBuilder: (ctx, i) {
                    final n = notifs[i];
                    final isUnread = n['read'] == false;
                    return Dismissible(
                      key: ValueKey(n['id']),
                      direction: DismissDirection.endToStart,
                      // P0-FL-39 · gone from view only once the server
                      // confirmed the delete; otherwise the row comes back.
                      confirmDismiss: (_) => _confirmDelete(n['id'] as String),
                      onDismissed: (_) {
                        setState(() => _deleted.add(n['id'] as String));
                        ref.invalidate(coachNotificationsProvider);
                      },
                      background: Container(
                        color: _error.withValues(alpha: 0.18),
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 20),
                        child: const Icon(Icons.delete_outline, color: _error)),
                      child: GestureDetector(
                      onTap: () {
                        if (isUnread) _markRead(n['id'] as String);
                      },
                      child: Container(
                        color: isUnread
                          ? _brand.withValues(alpha: 0.04)
                          : Colors.transparent,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 14),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 44, height: 44,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _brand.withValues(alpha: 0.12),
                                border: Border.all(
                                  color: _brand.withValues(alpha: 0.3), width: 1.5)),
                              child: const Icon(Icons.person_add_outlined,
                                color: _brand, size: 20)),
                            const SizedBox(width: 12),
                            Expanded(child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(children: [
                                  Expanded(
                                    child: Text(n['title'] as String? ?? '',
                                      style: TextStyle(
                                        color: _white,
                                        fontSize: 14,
                                        fontWeight: isUnread
                                          ? FontWeight.w700 : FontWeight.w500))),
                                  if (isUnread)
                                    Container(
                                      width: 8, height: 8,
                                      decoration: const BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: _brand)),
                                ]),
                                const SizedBox(height: 3),
                                Text(n['body'] as String? ?? '',
                                  style: TextStyle(
                                    color: _muted.withValues(alpha: 0.7),
                                    fontSize: 13, height: 1.4)),
                                const SizedBox(height: 4),
                                Text(_timeAgo(n['created_at'] as String?),
                                  style: TextStyle(
                                    color: _muted.withValues(alpha: 0.4),
                                    fontSize: 11)),
                              ])),
                          ]))));
                  })),
        ])));
  }
}
