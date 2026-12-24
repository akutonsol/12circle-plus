import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../features/checkins/domain/checkin_provider.dart'
    show coachSubmittedCheckinsProvider;
import '../../features/checkins/presentation/checkin_hub_sections.dart'
    show checkinHistoryProvider;
import '../../features/coach/domain/coach_ecosystem_provider.dart'
    show
        myAssignedProgramProvider,
        myHabitsProvider,
        myNutritionPlanProvider,
        sentInvitesProvider,
        todaysWorkoutProvider;
import '../../features/dashboard/domain/coach_triage_provider.dart'
    show coachTriageSignalsProvider;
import '../../features/coach/domain/coach_provider.dart'
    show
        assignedCoachProvider,
        clientRelationshipProvider,
        myCoachesProvider,
        pendingCoachProvider;
import '../../features/payments/domain/entitlements.dart' show clientPlanProvider;
import '../../features/habits/domain/habit_provider.dart'
    show liveHabitNotifierProvider;
import '../../features/nutrition/domain/nutrition_provider.dart'
    show nutritionGoalsProvider;
import '../../features/workout/domain/workout_provider.dart' show assignedWorkoutsProvider;
import '../identity/account_scope.dart' show isMixedSession, signedInUid;
import '../observability/app_failure.dart';
import 'browser_push.dart';

/// Re-reads what a new notification says has changed.
///
/// What a coach assigns reaches the client as a notification, and nothing else
/// tells these providers: they don't dispose and no table ticks them, so the
/// client read "assigned you a program" over a Home that still said there was
/// none until the app restarted.
///
/// `weekly_checkins` goes only to the coach, from `trg_notify_coach_on_checkin`
/// (004), when a client submits: the review queue, if it is open, gains one.
/// `checkin` goes only to the client, from `submitCoachFeedback`, when the
/// coach replies: the history and an open week then show the reply.
void refreshForNotification(
    String? type, void Function(ProviderOrFamily) invalidate) {
  switch (type) {
    case 'program_assigned':
      invalidate(assignedWorkoutsProvider);
      invalidate(myAssignedProgramProvider);
      invalidate(todaysWorkoutProvider);
    case 'nutrition_assigned':
      invalidate(myNutritionPlanProvider);
      // What the client's Nutrition, Meals and Meal plan screens show.
      invalidate(nutritionGoalsProvider);
    case 'habits_assigned':
      invalidate(myHabitsProvider);
      // The Habits screen.
      invalidate(liveHabitNotifierProvider);
    case 'weekly_checkins':
      invalidate(coachSubmittedCheckinsProvider);
      // Mission 15 (check-ins, round 2): and "Needs you today", which names
      // the clients waiting for a review.
      invalidate(coachTriageSignalsProvider);
    case 'checkin':
      invalidate(checkinHistoryProvider);
    // `request_approved` / `request_declined` go only to the client, from
    // `approveRequest` / `declineRequest`. An active relationship is also a
    // plan: `client_plan()` answers coach_guided for one.
    case 'request_approved':
      invalidate(assignedCoachProvider);
      invalidate(myCoachesProvider);
      invalidate(pendingCoachProvider);
      invalidate(clientRelationshipProvider);
      invalidate(clientPlanProvider);
    case 'request_declined':
      invalidate(pendingCoachProvider);
      invalidate(clientRelationshipProvider);
    // Mission 15 (coach–client D4): accept_coach_invite (218) tells both
    // parties. The coach's SENT INVITES then reads "Accepted", not the
    // "Pending" it kept until a restart; the coach's roster already follows
    // coach_client_relationships live. The invitee redeemed in the app, which
    // re-reads their coach as it does so.
    case 'invite_accepted':
      invalidate(sentInvitesProvider);
  }
}

/// Wraps the app and surfaces every new in-app notification as a native
/// browser notification (web). Subscribes to the signed-in user's
/// notifications in realtime; the first batch only primes the "seen" set so we
/// don't replay history on load.
/// How many of a member's notifications the live readers hold: the page the
/// Notifications screen shows (`fetchNotifications`' default).
const kNotificationPage = 50;

/// M23 · D-11 · what the watcher has seen, for one account: the ids it has
/// acted on (or primed with), and whether its first read has primed them.
///
/// Kept in the account's provider container (one per account generation,
/// `AccountScope`), not in the watcher's State. AppShell mounts the watcher,
/// and `/payment-success` and `/intake` are outside the shell: coming back
/// mounted a new watcher, which primed again and took whatever had arrived
/// meanwhile for history, so nothing it said had changed was re-read.
class _SeenNotifications {
  String? uid;
  final ids = <String>{};
  bool primed = false;
}

final _seenNotificationsProvider =
    Provider<_SeenNotifications>((ref) => _SeenNotifications());

class NotificationWatcher extends ConsumerStatefulWidget {
  final Widget child;
  const NotificationWatcher({super.key, required this.child});

  @override
  ConsumerState<NotificationWatcher> createState() => _NotificationWatcherState();
}

class _NotificationWatcherState extends ConsumerState<NotificationWatcher> {
  /// The signed-in account's ([_SeenNotifications]): it outlives this State.
  late final _SeenNotifications _seen = ref.read(_seenNotificationsProvider);

  /// The account's first read has primed [_seen]: what is not in it is new.
  bool get _primed => _seen.primed;

  /// This watcher has read the notifications once. Until then, what is new to
  /// the account arrived while no watcher was mounted: it is re-read for, but
  /// raises no browser notification (D-11).
  bool _caughtUp = false;
  StreamSubscription? _sub;
  StreamSubscription<AuthState>? _auth;
  String? _uid;
  Timer? _retry;
  Duration _retryDelay = _firstRetry;

  static const _firstRetry = Duration(seconds: 2);
  static const _maxRetry = Duration(minutes: 1);

  @override
  void initState() {
    super.initState();
    ensurePermission();
    _follow(_signedIn);
    // P0-FL-59a (A-31): follows the account itself. It was looked at only in
    // build: a sign-out kept the old account's subscription, and the next
    // account got nothing until something rebuilt this.
    _auth = Supabase.instance.client.auth.onAuthStateChange.listen((state) {
      if (!isMixedSession(state.session)) _follow(state.session?.user.id);
    }, onError: (Object _, StackTrace __) {});
  }

  String? get _signedIn => signedInUid();

  /// Drops the previous account's subscription; with nobody signed in there is
  /// none.
  void _follow(String? uid) {
    if (uid == _uid) return;
    _uid = uid;
    _retry?.cancel();
    _retryDelay = _firstRetry;
    _sub?.cancel();
    _sub = null;
    _caughtUp = false;
    // Another account (or nobody): what the last one saw is not this one's.
    // The same account, in a new watcher, keeps it (D-11).
    if (_seen.uid != uid) {
      _seen
        ..uid = uid
        ..ids.clear()
        ..primed = false;
    }
    if (uid != null) _listen(uid);
  }

  void _listen(String uid) {
    try {
      _sub = Supabase.instance.client
          .from('notifications')
          .stream(primaryKey: ['id'])
          .eq('recipient_id', uid)
          // R3-13: the newest page, not every row ever received on every
          // (re)connect — and past the 1000-row cap, an arbitrary 1000. A new
          // row is the newest, so it is always in it.
          .order('created_at', ascending: false)
          .limit(kNotificationPage)
          .listen((rows) {
        // These rows are [uid]'s; act on them only for [uid].
        if (!mounted || _uid != uid || _signedIn != uid) return;
        _retryDelay = _firstRetry;
        for (final r in rows) {
          final id = r['id']?.toString();
          if (id == null || _seen.ids.contains(id)) continue;
          _seen.ids.add(id);
          if (_primed) {
            refreshForNotification(r['type'] as String?, ref.invalidate);
            if (_caughtUp && r['read'] == false) {
              showBrowserNotification(
                r['title'] as String? ?? '12 Circle',
                r['body'] as String? ?? '',
              );
            }
          }
        }
        _seen.primed = true;
        _caughtUp = true;
        // M18 · MC-6: a failing read or channel was dropped without a trace
        // (the notifications list's stream records it). Recorded; listening
        // again is unchanged (onDone).
      }, onError: (Object e, StackTrace st) =>
          reportError('NotificationWatcher.stream', e, st),
          onDone: () => _listenAgainLater(uid));
    } catch (e, st) {
      reportError('NotificationWatcher.stream', e, st);
    }
  }

  /// The stream ends for good when one of its reads fails — supabase's stream
  /// builder unsubscribes and closes on a failed fetch, at start or on any
  /// reconnect — and `uid == _uid` kept [_subscribe] from ever opening another.
  /// One offline moment left this tab with no notifications and none of the
  /// refreshes above until it was reloaded. Listen again, backing off while it
  /// keeps failing. [_seen] and [_caughtUp] are kept, so whatever arrived while
  /// it was down is new and is acted on.
  void _listenAgainLater(String uid) {
    if (!mounted || _uid != uid) return;
    _retry?.cancel();
    final delay = _retryDelay;
    _retryDelay = delay * 2 > _maxRetry ? _maxRetry : delay * 2;
    _retry = Timer(delay, () {
      if (!mounted || _uid != uid) return;
      if (_signedIn != uid) return;
      _sub?.cancel();
      _listen(uid);
    });
  }

  @override
  void dispose() {
    _auth?.cancel();
    _retry?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
