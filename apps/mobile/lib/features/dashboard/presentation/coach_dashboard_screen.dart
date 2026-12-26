import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/time/local_day.dart' show localWeekStart;
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../auth/domain/auth_provider.dart';
import '../../../core/realtime/realtime.dart';
import '../../../core/realtime/reopen_when_done.dart';
export '../../../core/realtime/reopen_when_done.dart' show reopenWhenDone;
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
import '../../../core/widgets/app_top_nav.dart' show unreadDetail;
import '../domain/coach_triage_provider.dart';
import 'widgets/needs_you_today.dart';
import '../../checkins/domain/checkin_columns.dart';
import '../domain/checked_in_week.dart';
import '../domain/still_reading.dart';
import '../domain/session_as_log.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';
import '../../../core/utils/email_input.dart';
import '../../../core/utils/read_all_rows.dart';
import '../../admin/presentation/admin_chrome.dart' show AdminDialogControllers;
import '../../../core/widgets/spread_wrap.dart';
import '../../../core/widgets/line_width.dart';
import '../../../core/widgets/avatar_initial.dart';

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

// `reopenWhenDone` lives in core/realtime/reopen_when_done.dart (Mission 18 ·
// MC-1: the chat uses it too); re-exported above for existing importers.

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
///
/// M25 · PS-I4-08 · the live list holds only the newest
/// [coachNotificationsShown]. While it is full, older ones may be unread too,
/// and counting the list alone showed no badge for a coach whose newest were
/// all read: the count is then the server's ([_coachUnreadCountProvider]),
/// never less than the list's own. A list that is not full holds them all.
final unreadNotificationCountProvider = Provider<int?>((ref) {
  final async = ref.watch(_unreadNotificationsHeldProvider);
  if (async.hasError || !async.hasValue) return null;
  final rows = async.requireValue;
  final listed = rows.where((n) => n['read'] == false).length;
  if (rows.length < coachNotificationsShown) return listed;
  final count = heldFor(
      hasAuthClient
          ? ref.watch(currentUserProvider.select((u) => u?.id))
          : null,
      ref.watch(_coachUnreadCountProvider));
  // REVIEW_W3 F1: a failed re-count keeps the LAST count as its value
  // (Riverpod carries it through an error), so "9+" stayed after all were
  // read. A failed count is no count: the window's, as documented below.
  final counted = count.hasError ? null : count.valueOrNull?.firstOrNull;
  return counted == null || counted < listed ? listed : counted;
});

/// M25 · PS-I4-08 · how many of the signed-in coach's notifications are
/// unread, counted by the server (one HEAD, no rows), as a one-element list
/// so it is marked as theirs like the other reads ([ownedRead]). Read again
/// whenever the live list changes, and only while that list is full: a list
/// that is not full holds every notification, so nothing is asked.
///
/// A count that cannot be read is reported, and the bell keeps the list's own
/// count, as before: the list itself was read, so it is not "couldn't check".
final _coachUnreadCountProvider = FutureProvider<List<int>>((ref) async {
  final owner = ref.watch(currentUserProvider.select((u) => u?.id));
  final held = ref.watch(_unreadNotificationsHeldProvider);
  if (owner == null || held.hasError || !held.hasValue) return const [];
  if (held.requireValue.length < coachNotificationsShown) return const [];
  return ownedRead(owner, () async {
    try {
      return [
        await _supabase
            .from('notifications')
            .count(CountOption.exact)
            .eq('recipient_id', owner)
            .eq('read', false)
      ];
    } catch (e, st) {
      reportError('coachUnreadNotificationCount', e, st);
      rethrow;
    }
  });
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
/// The status SENT INVITES shows for [inv] at [now].
///
/// Mission 15 (coach–client D4): the server never writes 'expired'. An invite
/// past its `expires_at` stays 'pending', and accept_coach_invite (migration
/// 218) refuses it (`expires_at <= now()`). Drawn as stored, an invite that can
/// no longer be accepted read "Pending" for ever. Only that case is derived; an
/// expiry that cannot be read is not guessed, and NULL never expires.
@visibleForTesting
String inviteStatusShown(Map<String, dynamic> inv, DateTime now) {
  final status = inv['status'] as String? ?? 'pending';
  if (status != 'pending') return status;
  final raw = inv['expires_at'];
  final expires = raw is String ? DateTime.tryParse(raw) : null;
  if (expires != null && !expires.isAfter(now)) return 'expired';
  return status;
}

final coachClientsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  // P0-FL-59f: by id only, and the rows are marked as theirs (here and in the
  // two weekly reads below).
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // Live: re-fetch when a relationship changes (new client, status flip) —
  // and not on the ticker's initial 0, which read the whole list a second
  // time on open (mission 16; as streakProvider).
  watchTableChanges(ref, 'coach_client_relationships');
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
    // REVIEW_W2b R2: each next read only while that coach is still signed in,
    // as the week's workouts read (W2b G) and `_stillMine`.
    if (accountLeft(uid)) {
      throw StateError('coach roster: the signed-in account changed');
    }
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
    if (accountLeft(uid)) {
      throw StateError('coach roster: the signed-in account changed');
    }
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
  watchTableChanges(ref, 'coach_client_relationships');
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
  watchTableChanges(ref, 'weekly_checkins');
  return ownedRead(uid, () async {
    final ids = await _coachClientIds();
    // REVIEW_W2b R2: the week's check-ins only while that coach is still
    // signed in (after the client-ids read, as the week's workouts read).
    if (accountLeft(uid)) {
      throw StateError('coach week check-ins: the signed-in account changed');
    }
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
/// active relationship row. What guards that row (M21 · C-11: this said
/// `113:223` revoked `authenticated` from `coach_client_relationships`
/// entirely, so the row could not be forged — 113 re-grants it in the same
/// file):
///
///   * 113 revokes everything at :222-223, then re-grants `authenticated`
///     column-level SELECT, INSERT and UPDATE on every column except
///     `invite_token` / `invite_id` (:232-246). DELETE is not re-granted.
///   * 113's insert policy (:271) lets a CLIENT insert its own row as
///     `pending` or `active`, naming any coach (its own data, its consent),
///     and a COACH insert only a `pending` row it initiated. Its update
///     policy (:292) lets a coach leave a row `active` only when the client
///     initiated it, and `trg_relationship_integrity` (:175) stops the
///     parties or `initiated_by` being rewritten. So a coach cannot open an
///     active relationship with a client who never asked for one.
///   * But that update policy lets the coach write `active` on a
///     client-initiated row from ANY earlier status, so a coach the client
///     ended can restore the relationship, and this read with it (M21 C-01).
///     203 (`trg_relationship_transitions`) closes that. It is authored and
///     locally verified, NOT applied to QA:
///     `supabase/expected_applied.json` lists 203 as pending. 203 also leaves
///     what acts for someone else to its own rules: the SECURITY DEFINER
///     invite acceptance, and the Stripe webhook, which runs as the service
///     role (no signed-in user: 203's `v_uid IS NULL` path).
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
  watchTableChanges(ref, 'workout_sessions');
  return ownedRead(uid, () async {
    final ids = await _coachClientIds();
    // REVIEW_W3b G2: and page 1 too only while that coach is still signed in
    // (after the client-ids read, as `_stillMine` and compliance_service).
    if (accountLeft(uid)) {
      throw StateError('coach week workouts: the signed-in account changed');
    }
    if (ids.isEmpty) return []; // no clients → no data (was showing ALL platform workouts)
    final now = DateTime.now();
    // M18 · WEEK: by the calendar (a 24-hour step back lost Monday late on the
    // Sunday the clocks go back).
    final start = localWeekStart(now);
    // M25 · PS-I4-11: every row, a page at a time. One read stopped at
    // PostgREST's 1000 rows (about 145 clients x 7), without an error, and
    // the rows dropped were the oldest of the week: the total and some
    // clients' counts read short. `id` is selected and ordered last, as
    // readAllRows needs.
    // REVIEW_W3 F4: each page after the first only while the coach who
    // started the read is still signed in, as the other paged coach reads
    // (coach_triage_provider `_stillMine`; M24 · M22-C08-F6).
    final data = await readAllRows(
        () => _supabase
            .from('workout_sessions')
            .select('id, user_id, workout_title, completed_at, duration_seconds')
            .inFilter('user_id', ids)
            .eq('status', 'completed')
            // The instant of local Monday midnight. A zoneless string is read
            // as UTC, so the week began at Monday 00:00 UTC, not the coach's
            // Monday.
            .gte('completed_at', start.toUtc().toIso8601String())
            .order('completed_at', ascending: false)
            .order('id', ascending: true),
        beforeNextPage: () {
      if (accountLeft(uid)) {
        throw StateError('coach week workouts: the signed-in account changed');
      }
    });
    // `duration_seconds` here; `duration_minutes` on the old table. Converted
    // at the boundary so the four call sites below are untouched.
    return [
      for (final row in data)
        sessionAsWorkoutLog(Map<String, dynamic>.from(row))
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

  /// J5 · requests whose answer is on its way. Such a request takes no second
  /// answer: Accept tapped twice, or Accept then Decline, sent both, and the
  /// second (which matched no pending row) said "Couldn't …" after the first
  /// had said it worked.
  final Set<String> _answering = {};

  Future<void> _answerOnce(String relId, Future<void> Function() answer) async {
    if (_answering.contains(relId)) return;
    setState(() => _answering.add(relId));
    try {
      await answer();
    } finally {
      if (mounted) {
        setState(() => _answering.remove(relId));
      } else {
        _answering.remove(relId);
      }
    }
  }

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

  /// The header above the Clients tab's roster (Needs you today, Client
  /// Intelligence). M17 · UX-9 · `All N clients` scrolls past it to the
  /// roster; it went to this screen, so nothing happened.
  final _rosterHeader = GlobalKey();

  void _showRoster() {
    // The list is found from its own header, not through a controller of
    // its own: a list with its own controller is not the screen's primary
    // one, and on iOS a tap on the status bar no longer scrolled it to the
    // top (review of UX-9, F5).
    final headerCtx = _rosterHeader.currentContext;
    final header = headerCtx?.findRenderObject();
    final list = headerCtx == null ? null : Scrollable.maybeOf(headerCtx);
    if (header is! RenderBox || list == null) return;
    final p = list.position;
    // The list's 16 dp top padding stays above the first client.
    p.animateTo(
        header.size.height.clamp(p.minScrollExtent, p.maxScrollExtent),
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOutCubic);
  }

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
              // Mission 17 · UX-7 · named (it announced an unlabelled image).
              NamedIconButton(
                label: 'Profile',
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
                // M25 · FIX4 · M25-A11Y-03: while the badge draws a count,
                // the bell says it, in the member bell's words
                // ([unreadDetail], app_scaffold): "Notifications, 3 unread".
                // No badge, no count said: "Notifications", as before.
                label: ref.watch(unreadNotificationCheckFailedProvider)
                    ? "Notifications — couldn't check for new ones"
                    : switch (ref.watch(unreadNotificationCountProvider)) {
                        final unread? when unread > 0 =>
                          'Notifications, ${unreadDetail(unread)}',
                        _ => 'Notifications',
                      },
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
                        // M25 · EA-I4-15: at least 16 x 16 (16 x 16 at 1x, as
                        // before), and as large as its count at large text:
                        // a fixed box cut "9+" off. Fully rounded: the circle
                        // it was while square, a pill when the count is wider
                        // or taller (the member's bell, app_scaffold, grows
                        // the same way).
                        child: Container(
                          constraints:
                              const BoxConstraints(minWidth: 16, minHeight: 16),
                          decoration: BoxDecoration(
                            color: _error,
                            borderRadius: BorderRadius.circular(999),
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
              // Mission 17 · UX-7 · named, after the sheet it opens; it was
              // a bare GestureDetector a screen reader could not name.
              NamedIconButton(
                label: 'Coach Tools',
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
                  ref.invalidate(coachTriageSignalsProvider);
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
                  checkinsReading: checkinsReading,
                  workoutsReading: workoutsReading,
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
          // M17 · UX-8 · a 3-column grid of fixed-shape tiles: from 1.3× text,
          // or a label wider than its tile (320 dp), the tiles overflowed or
          // broke a word. The grid is kept while every label fits its tile on
          // one line; otherwise the tools are full-width rows.
          // `box`'s context is the sheet's, popped before a tool runs: the
          // tools use the screen's [context].
          LayoutBuilder(builder: (boxCtx, box) {
            final tools = <(IconData, String, Color, VoidCallback)>[
              (Icons.calendar_month_rounded, 'Availability', const Color(0xFF6FFBBE),
                () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CoachAvailabilityScreen()))),
              (Icons.business_center_rounded, 'Business', const Color(0xFFDDB7FF),
                () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CoachBusinessScreen()))),
              (Icons.fact_check_rounded, 'Compliance', const Color(0xFFFFD479),
                () => context.push('/compliance')),
              (Icons.auto_awesome_rounded, 'Copilot', const Color(0xFFB76DFF),
                () => context.push('/coach-copilot')),
              (Icons.calendar_view_week_rounded, 'Program AI', const Color(0xFFA855F7),
                () => context.push('/program-designer')),
              (Icons.sync_rounded, 'Adapt', const Color(0xFF6FFBBE),
                () => context.push('/continuous-coaching')),
              (Icons.rate_review_rounded, 'Reviews', const Color(0xFFFFD479),
                () => context.push('/weekly-review')),
              (Icons.library_books_rounded, 'Programs', const Color(0xFFA855F7),
                () => context.push('/program-builder')),
              (Icons.fitness_center_rounded, 'Exercises', const Color(0xFFB76DFF),
                () => context.push('/exercise-database')),
              (Icons.workspace_premium_rounded, 'My Plan', const Color(0xFFFFD479),
                () => context.push('/coach-plan')),
              (Icons.payments_rounded, 'Packages', const Color(0xFF6FFBBE),
                () => context.push('/coach-packages')),
              (Icons.account_balance_wallet_rounded, 'Payments', const Color(0xFF6FFBBE),
                () => context.push('/coach-payments')),
              (Icons.groups_rounded, 'Classes', const Color(0xFF60A5FA),
                () => context.push('/coach-classes')),
              (Icons.refresh_rounded, 'Refresh', const Color(0xFFADC6FF), () {
                ref.invalidate(coachClientsProvider);
                ref.invalidate(clientCheckinsProvider);
                ref.invalidate(clientWorkoutLogsProvider);
                ref.invalidate(coachSubmittedCheckinsProvider);
                ref.invalidate(coachTriageSignalsProvider);
              }),
            ];
            final tileWidth = (box.maxWidth - 2 * 12) / 3;
            final grid = !_largeText(boxCtx) && tools.every((t) =>
                _lineWidth(boxCtx, t.$2, _toolLabelStyle) <= tileWidth - 12);
            if (!grid) {
              return Column(children: [
                for (final t in tools) ...[
                  _toolRow(sheetCtx, t.$1, t.$2, t.$3, t.$4),
                  const SizedBox(height: 8),
                ],
              ]);
            }
            return GridView.count(
              crossAxisCount: 3,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.95,
              children: [
                for (final t in tools) _toolTile(sheetCtx, t.$1, t.$2, t.$3, t.$4),
              ]);
          }),
        ]))),
    );
  }

  static const _toolLabelStyle =
      TextStyle(color: _white, fontSize: 12, fontWeight: FontWeight.w600);

  /// M17 · UX-8 · a tool is a button named by its label: it was a bare
  /// GestureDetector, heard as text.
  Widget _toolButton(BuildContext sheetCtx, String label, VoidCallback onTap,
      Widget child) {
    void open() { Navigator.pop(sheetCtx); onTap(); }
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      onTap: open,
      child: GestureDetector(
        onTap: open,
        behavior: HitTestBehavior.opaque,
        child: child));
  }

  /// A tool as a full-width row (large text, or a label wider than a tile).
  Widget _toolRow(BuildContext sheetCtx, IconData icon, String label, Color color, VoidCallback onTap) {
    return _toolButton(sheetCtx, label, onTap, Container(
      constraints: const BoxConstraints(minHeight: 56),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF08050F),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _border)),
      child: Row(children: [
        Container(
          width: 40, height: 40,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(12)),
          child: Icon(icon, color: color, size: 20)),
        const SizedBox(width: 12),
        Expanded(child: Text(label, style: _toolLabelStyle)),
      ])));
  }

  Widget _toolTile(BuildContext sheetCtx, IconData icon, String label, Color color, VoidCallback onTap) {
    return _toolButton(sheetCtx, label, onTap, Container(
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
          Text(label, style: _toolLabelStyle),
        ])));
  }

  Widget _buildClientsTab(
    List<Map<String, dynamic>> clients,
    List<Map<String, dynamic>> checkins,
    List<Map<String, dynamic>> workouts, {
    required bool failed,
    required bool reading,
    // M18 · CW-5: the check-ins (workouts) still being read. Their empty
    // stand-in is not "nobody checked in": no Missed CI count, no advice from
    // it and no "No check-in" on the rows until the list arrives (D4).
    bool checkinsReading = false,
    bool workoutsReading = false,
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
    final aiRecs = _generateCoachRecs(clients, checkins, workouts,
        checkinsKnown: !checkinsReading, workoutsKnown: !workoutsReading);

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
        // Mission 15 (check-ins, round 2): the triage card is on this list
        // (index 0); it was the one thing a pull did not re-read, so its
        // failure stayed until the coach left the screen.
        ref.invalidate(coachTriageSignalsProvider);
      },
      child: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: clients.length + 1,
        itemBuilder: (_, i) {
          // ── Client Intelligence header (index 0) ──
          if (i == 0) {
            return Column(
                key: _rosterHeader,
                crossAxisAlignment: CrossAxisAlignment.start, children: [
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
                    onAllClients: _showRoster,
                  ),
                ),
              ),
              // Section header
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(children: [
                  const Icon(Icons.auto_awesome, color: _brand, size: 14),
                  const SizedBox(width: 6),
                  // UX-59: the title wraps at large text, not off the row.
                  const Flexible(child: Text('CLIENT INTELLIGENCE',
                    style: TextStyle(color: _brand, fontSize: 11,
                      fontWeight: FontWeight.w700, letterSpacing: 1))),
                ])),
              // Metrics row — 5 chips: Total, At-Risk, High Risk, Missed Check-Ins, AI Recs
              Wrap(spacing: 6, runSpacing: 6, children: [
                _IntelChip('Total',        '${clients.length}',  Icons.people_outline,              _primary),
                _IntelChip('At-Risk',      '$atRisk',            Icons.report_problem_outlined,      _error),
                _IntelChip('High Risk',    '$highRisk',          Icons.health_and_safety_outlined,   const Color(0xFFFFB4AB)),
                _IntelChip('Missed CI',    checkinsReading ? '—' : '$missedCheckin', Icons.event_busy_outlined, _muted),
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
                      const Flexible(child: Text('AI RECOMMENDATIONS',
                        style: TextStyle(color: _brand, fontSize: 10,
                          fontWeight: FontWeight.w700, letterSpacing: 0.5))),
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

          // M17 · UX-10 · [tab]: the card opens Overview; its "Progress"
          // button, which had no handler (a tap fell through to the card),
          // opens Progress.
          void openClient({int tab = 0}) {
            if (stoppedFor(owner ?? unknownOwner, 'CoachDashboard.openClient',
                'open client')) {
              return;
            }
            final name = '${client['first_name'] ?? ''} ${client['last_name'] ?? ''}'.trim();
            Navigator.push(context, MaterialPageRoute(builder: (_) =>
              ClientDetailScreen(clientId: userId, clientName: name.isEmpty ? 'Client' : name,
                owner: owner, initialTab: tab)));
          }

          return GestureDetector(
            onTap: openClient,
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
              // UX-59: at large text the badge is held to 45% of the row (it
              // wraps there) so the name keeps the rest; at 1x it is smaller
              // than that and nothing moves.
              LayoutBuilder(builder: (_, row) => Row(children: [
                // Avatar
                Container(
                  width: 46, height: 46,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _brand.withValues(alpha: 0.15),
                    border: Border.all(color: _brand.withValues(alpha: 0.3))),
                  alignment: Alignment.center,
                  child: AvatarInitial(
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
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: row.maxWidth * 0.45),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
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
                  else if (!checkinsReading)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: _border)),
                      child: Text("No check-in",
                        style: TextStyle(color: _muted.withValues(alpha: 0.5),
                          fontSize: 9, fontWeight: FontWeight.w600))),
                ])),
              ])),
              if (hasCheckedIn) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(12)),
                  child: _StatWrap(
                    children: [
                      _MiniStat("Mood",   "${checkin['mood'] ?? '-'}/5",    Icons.sentiment_satisfied_outlined, _primary),
                      _MiniStat("Energy", "${energy}/5",                      Icons.bolt,                         energy <= 2 ? _error : _tertiary),
                      _MiniStat("Stress", "${stress}/5",                      Icons.psychology_outlined,           stress >= 4 ? _error : _muted),
                      _MiniStat("Sleep",  "${checkinSleepHours(checkin) ?? '-'}h",Icons.bedtime_outlined,             _primary),
                      _MiniStat("Workouts","$workoutCount",                    Icons.fitness_center_outlined,      _brand),
                    ])),
              ],
              const SizedBox(height: 12),
              // Review of UX-10, F6: buttons named by their words, 44 dp.
              _ButtonPair(labels: const ['Message', 'Progress'],
                  first: MergeSemantics(child: Semantics(button: true,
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
                      // Review of UX-10, F6: a 44 dp target.
                      constraints: const BoxConstraints(minHeight: 44),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: _brand.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: _brand.withValues(alpha: 0.3))),
                      alignment: Alignment.center,
                      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Icon(Icons.chat_bubble_outline, color: _brand, size: 14),
                        const SizedBox(width: 5),
                        Flexible(child: Text("Message", style: TextStyle(color: _brand,
                          fontSize: 12, fontWeight: FontWeight.w600))),
                      ]))))),
                  second: MergeSemantics(child: Semantics(button: true,
                  child: GestureDetector(
                  onTap: () => openClient(tab: 3),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: _border)),
                    alignment: Alignment.center,
                    child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.bar_chart, color: _muted.withValues(alpha: 0.6), size: 14),
                      const SizedBox(width: 5),
                      Flexible(child: Text("Progress", style: TextStyle(color: _muted.withValues(alpha: 0.6),
                        fontSize: 12, fontWeight: FontWeight.w600))),
                    ]))))),
              ),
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
                final answering = _answering.contains(req['id']);
                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: _card,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: _brand.withValues(alpha: 0.3))),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    // UX-59: the badge is held to 45% of the row at large text.
                    LayoutBuilder(builder: (_, row) => Row(children: [
                      Container(
                        width: 44, height: 44,
                        decoration: BoxDecoration(shape: BoxShape.circle, color: _brand.withValues(alpha: 0.15)),
                        alignment: Alignment.center,
                        child: AvatarInitial(name.isNotEmpty ? name[0].toUpperCase() : 'C',
                          style: const TextStyle(color: _brand, fontSize: 18, fontWeight: FontWeight.w800))),
                      const SizedBox(width: 12),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(name.isEmpty ? 'New Client' : name,
                          style: const TextStyle(color: _white, fontSize: 15, fontWeight: FontWeight.w700)),
                        if (subtitle.isNotEmpty) Text(subtitle,
                          style: const TextStyle(color: _muted, fontSize: 12)),
                      ])),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: row.maxWidth * 0.45),
                        child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: _tertiary.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: _tertiary.withValues(alpha: 0.3))),
                        child: const Text('Pending', style: TextStyle(color: _tertiary, fontSize: 10, fontWeight: FontWeight.w700)))),
                    ])),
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
                    Opacity(
                     opacity: answering ? 0.4 : 1,
                     child: Row(children: [
                      Expanded(child: GestureDetector(
                        onTap: answering
                            ? null
                            : () => _answerOnce(req['id'] as String,
                                () => _declineRequest(req['id'] as String,
                                    req['client_id'] as String, owner)),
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
                        onTap: answering
                            ? null
                            : () => _answerOnce(req['id'] as String,
                                () => _approveRequest(req['id'] as String,
                                    req['client_id'] as String, owner)),
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(colors: [_brand, Color(0xFF6FFBBE)]),
                            borderRadius: BorderRadius.circular(10)),
                          alignment: Alignment.center,
                          child: const Text('Accept', style: TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w700))))),
                    ])),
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
                final status = inviteStatusShown(inv, DateTime.now());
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
    // M26 · W2 · M26-TRI-04: taken before the await; the list is re-read for
    // [owner] (refreshForAccount), this dashboard open or not.
    final container = ProviderScope.containerOf(context, listen: false);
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
      if (said != null) {
        // M26 · W2 · M26-TRI-04: in [owner]'s generation NOW (`mounted`
        // skipped it after A -> B -> A); nothing for another account.
        // M32 · LA-1 (M27R B4-F4 class): an answer that was lost may hide an
        // accepted client: the roster is read again too, as after a success,
        // or the request left Pending and the client was in neither list. A
        // refusal the server answered re-reads Pending only, as before.
        final lost = isNetworkFailure(e);
        refreshForAccount(container, owner, (live) {
          live.invalidate(pendingRequestsProvider);
          if (lost) live.invalidate(coachClientsProvider);
        });
      }
      if (said != null && mounted && !accountLeft(owner)) {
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
    // M26 · W2 · M26-TRI-04: in [owner]'s generation NOW (`if (!mounted)`
    // skipped them after A -> B -> A).
    refreshForAccount(container, owner, (live) {
      live.invalidate(pendingRequestsProvider);
      live.invalidate(coachClientsProvider);
    });
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Client accepted!'), backgroundColor: _brand));
  }

  Future<void> _declineRequest(String relId, String clientId, String? owner) async {
    const origin = 'CoachDashboard._declineRequest';
    final asCoach = owner ?? unknownOwner;
    if (stoppedFor(asCoach, origin, 'decline request')) return;
    // M26 · W2 · M26-TRI-04: taken before the await; the list is re-read for
    // [owner] (refreshForAccount), this dashboard open or not.
    final container = ProviderScope.containerOf(context, listen: false);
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
      if (said != null) {
        // M26 · W2 · M26-TRI-04: in [owner]'s generation NOW (`mounted`
        // skipped it after A -> B -> A); nothing for another account.
        refreshForAccount(container, owner,
            (live) => live.invalidate(pendingRequestsProvider));
      }
      if (said != null && mounted && !accountLeft(owner)) {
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
    // M26 · W2 · M26-TRI-04: in [owner]'s generation NOW (`if (!mounted)`
    // skipped them after A -> B -> A).
    refreshForAccount(container, owner, (live) {
      live.invalidate(pendingRequestsProvider);
    });
    if (!mounted) return;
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
    // J3: said under the field, before anything is written.
    String? emailError;
    showModalBottomSheet(
      context: context,
      backgroundColor: _card,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      // M25 · I4A-10: [emailCtrl] is disposed with the sheet's own subtree,
      // after its closing animation (H-14's helper); it leaked one per sheet.
      builder: (_) => AdminDialogControllers(controllers: [emailCtrl], child: OpenedByAccount(owner: owner, child: StatefulBuilder(builder: (ctx, setSt) => Padding(
        padding: EdgeInsets.fromLTRB(20, 24, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
        // UX-6: scrolls when the keyboard leaves too little room (a short
        // phone, large text): it overflowed and cut off Send Invite.
        child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Invite a Client', style: TextStyle(color: _white, fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          const Text("We'll send them an email with your invite link", style: TextStyle(color: _muted, fontSize: 13)),
          const SizedBox(height: 20),
          TextField(
            controller: emailCtrl,
            keyboardType: TextInputType.emailAddress,
            style: const TextStyle(color: _white),
            onChanged: (_) {
              if (emailError != null) setSt(() => emailError = null);
            },
            decoration: InputDecoration(
              hintText: 'client@email.com', hintStyle: const TextStyle(color: _muted),
              errorText: emailError,
              prefixIcon: const Icon(Icons.email_outlined, color: _muted),
              filled: true, fillColor: _bg,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _border)),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _border)),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _brand))),
          ),
          const SizedBox(height: 16),
          SizedBox(width: double.infinity, child: ElevatedButton(
            onPressed: sending ? null : () async {
              // J3: a blank tap did nothing at all, and any other text was
              // written as a Pending invite.
              final typed = emailCtrl.text.trim();
              if (!isPlausibleEmail(typed)) {
                setSt(() => emailError = typed.isEmpty
                    ? "Enter your client's email address."
                    : "That doesn't look like an email address.");
                return;
              }
              if (stoppedFor(owner, 'CoachDashboard.sendInvite', 'send invite')) {
                emailCtrl.clear();
                return;
              }
              setSt(() => sending = true);
              final coachId = owner ?? '';
              final messenger = ScaffoldMessenger.of(context);
              // M25 · FIX4 · M25-SEC-01: taken before the wait, as the I4A-04
              // sites do. The coach tabs are a plain ShellRoute, so another
              // tab disposes this screen, and its `ref` threw after the send
              // before "Invite sent!" was said.
              final container = ProviderScope.containerOf(context, listen: false);
              try {
                await ref.read(coachRelServiceProvider).sendInvite(coachId, emailCtrl.text.trim());
              } catch (e) {
                // Said "Invite sent!" over a failed email, and a failed insert
                // escaped the button with the spinner still turning.
                reportError('CoachDashboard.sendInvite', e);
                if (!stillSignedIn(owner)) return;
                if (ctx.mounted) setSt(() => sending = false);
                // M25 · FIX4 · M25-SEC-01 (I4A-X3-F6): A -> B -> A passes the
                // identity check, but A's first tree, and this messenger,
                // went with the switch to B.
                if (messenger.mounted) {
                  messenger.showSnackBar(const SnackBar(
                      content: Text("Couldn't send the invite — check your connection and try again.")));
                }
                return;
              }
              if (stoppedFor(owner, 'CoachDashboard.sendInvite', 'report sent invite')) return;
              // M25 · FIX5: [owner]'s generation's container now (A -> B ->
              // A: not this one, disposed).
              refreshForAccount(
                  container, owner, (c) => c.invalidate(sentInvitesProvider));
              // M25 · I4A-08: said even when the sheet was closed during the
              // send, through the messenger captured before it (as a failure
              // is). It was said only while the sheet was open, so a coach
              // who had closed it heard nothing and sent the invite again.
              if (ctx.mounted) Navigator.pop(ctx);
              if (messenger.mounted) {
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
        ])),
      )))),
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
                // UX-59: the points are held to 45% of the row at large text.
                child: LayoutBuilder(builder: (_, row) => Row(children: [
                  Text(medal, style: const TextStyle(fontSize: 20)),
                  const SizedBox(width: 12),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(name.isEmpty ? 'Client' : name,
                      style: const TextStyle(color: _white, fontSize: 14, fontWeight: FontWeight.w600)),
                    if (isAtRisk) const Text('⚠️ Needs attention', style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 11)),
                  ])),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: row.maxWidth * 0.45),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Text('$total pts', style: TextStyle(
                      color: isAtRisk ? const Color(0xFFFFB4AB) : i < 3 ? _tertiary : _primary,
                      fontSize: 16, fontWeight: FontWeight.w800)),
                    Text('W:${e['workout_points'] ?? 0} N:${e['nutrition_points'] ?? 0} H:${e['habits_points'] ?? 0}',
                      style: const TextStyle(color: _muted, fontSize: 10)),
                  ])),
                ])),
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
                child: AvatarInitial(name[0].toUpperCase(),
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
            _StatWrap(children: [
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
        var timeAgo = DateTime.now().difference(dt);
        // M25 · NUM-10: `completed_at` is the member's device clock; one
        // running fast put the workout in the future here ("-3m ago"). A
        // negative age reads as zero, as a workout just finished does.
        if (timeAgo.isNegative) timeAgo = Duration.zero;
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
              child: AvatarInitial(name[0].toUpperCase(),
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
  List<Map<String, dynamic>> workouts, {
  bool checkinsKnown = true,
  bool workoutsKnown = true,
}) => _generateCoachRecs(clients, checkins, workouts,
    checkinsKnown: checkinsKnown, workoutsKnown: workoutsKnown);

/// M18 · CW-5: [checkinsKnown] / [workoutsKnown] false while that list is
/// still being read: an advice drawn from its empty stand-in ("N clients have
/// not submitted a check-in", "No client workouts logged") is left out.
List<String> _generateCoachRecs(
  List<Map<String, dynamic>> clients,
  List<Map<String, dynamic>> checkins,
  List<Map<String, dynamic>> workouts, {
  bool checkinsKnown = true,
  bool workoutsKnown = true,
}) {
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
  if (checkinsKnown && missedCI > 0) recs.add('$missedCI client${missedCI > 1 ? 's' : ''} have not submitted a check-in — send a follow-up message.');
  if (noProgram > 0) recs.add('$noProgram coached client${noProgram > 1 ? 's' : ''} still unassigned a program — assign one to improve engagement.');
  if (highStress > 1) recs.add('$highStress clients showing high stress this week — consider scheduling a deload or recovery focus.');
  if (lowEnergy > 1) recs.add('$lowEnergy clients reporting low energy — check nutrition targets and sleep habits.');
  if (programRate < 50 && total >= 3) recs.add('Only ${programRate.toStringAsFixed(0)}% of clients have a program assigned — increase to improve compliance scores.');
  if (workoutsKnown && workouts.isEmpty && total > 0) recs.add('No client workouts logged this week — check in on motivation and adherence.');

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
          const Flexible(child: Text('COACH SUCCESS METRICS',
            style: TextStyle(color: _brand, fontSize: 10,
              fontWeight: FontWeight.w700, letterSpacing: 0.5))),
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

/// UX-59: the stats spread across the row as before while they fit (a
/// spaceAround Wrap with no spacing places them as the spaceAround Row did),
/// and wrap onto a further line at large text instead of overflowing.
class _StatWrap extends StatelessWidget {
  final List<Widget> children;
  const _StatWrap({required this.children});

  @override
  Widget build(BuildContext context) => SizedBox(
      width: double.infinity,
      child: Wrap(
          alignment: WrapAlignment.spaceAround,
          crossAxisAlignment: WrapCrossAlignment.center,
          runSpacing: 8,
          children: children));
}

/// UX-59: two buttons side by side while both labels fit in half the row, one
/// above the other when the member's text size leaves no room for that.
class _ButtonPair extends StatelessWidget {
  final List<String> labels;
  final Widget first, second;
  const _ButtonPair(
      {required this.labels, required this.first, required this.second});

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        const label = TextStyle(fontSize: 12, fontWeight: FontWeight.w600);
        // A 14 dp icon, a 5 dp gap and the 1 dp border either side.
        final half = (c.maxWidth - 8) / 2;
        final fits =
            labels.every((l) => 21 + lineWidth(context, l, label) <= half);
        if (fits) {
          return Row(children: [
            Expanded(child: first),
            const SizedBox(width: 8),
            Expanded(child: second),
          ]);
        }
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              first,
              const SizedBox(height: 8),
              second,
            ]);
      });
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
  ///
  /// M26 · FOLLOW1: the list is re-read after a confirmed write on the coach's
  /// container of now, this sheet gone or not (A -> B -> A). With
  /// [rereadShown] false only a gone sheet re-reads here: the row swiped from
  /// a sheet still shown is re-read by its `onDismissed`.
  Future<bool> _run(String key, String origin, String what,
      _SheetWrite write, {String? onNoRow, bool rereadShown = true}) async {
    if (_busy.contains(key)) return false;
    if (accountLeft(_owner)) {
      reportError('CoachNotificationsSheet.$origin',
          StateError('$what: the signed-in account changed'));
      return false;
    }
    final container = ProviderScope.containerOf(context, listen: false);
    final writer = signedInUid();
    void reread() => refreshForAccount(container, writer,
        (live) => live.invalidate(coachNotificationsProvider));
    setState(() => _busy.add(key));
    try {
      await write();
      if (rereadShown || !mounted) reread();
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
      // Re-read, so what the server holds is what the list shows.
      if (noRow) reread();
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
      }
      return false;
    }
  }

  Future<void> _markRead(String id) => _run('read:$id', 'markRead',
      'mark this notification as read', () => widget.onMarkRead(id));

  /// UX-3 · 0 rows is not always a failure here — another device may have
  /// marked them read first — so it is said as "nothing changed" and the
  /// list is re-read; never as done, never as "Couldn't".
  Future<void> _markAllRead() => _run('all-read', 'markAllRead',
      'mark your notifications as read', widget.onMarkAllRead,
      onNoRow: 'Nothing was marked read — your list may have changed. '
          'Refreshing it now.');

  Future<void> _clearAll() => _run(
      'clear', 'clearAll', 'clear your notifications', widget.onClearAll);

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
      'delete this notification', () => widget.onDelete(id),
      rereadShown: false);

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
          // drop under the title instead of overflowing (UX-1). M17 · UX-25:
          // a SpreadWrap — in this centring Column a bare Wrap was only as
          // wide as its items, and the header sat in the middle of the sheet.
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 12, 0),
            child: SpreadWrap(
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

// ── Fit helpers (M17 · UX-8, as Home's, Activity's and Directory's) ─────────

/// Text is scaled past 1.3×.
bool _largeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(12) > 12 * 1.3;

/// How wide [text] is on one line, as it will be drawn (style and scale).
double _lineWidth(BuildContext context, String text, TextStyle style) {
  final p = TextPainter(
    text: TextSpan(text: text,
      style: Theme.of(context).textTheme.bodyMedium?.merge(style) ?? style),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context))..layout();
  final w = p.width;
  p.dispose();
  return w;
}
