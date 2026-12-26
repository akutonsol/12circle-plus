import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/notifications/notification_watcher.dart' show refreshForNotification;
import '../../auth/domain/auth_provider.dart';
import '../../payments/domain/entitlements.dart';
import '../../workout/domain/workout_provider.dart';

enum CoachingMode {
  selfGuided,
  aiGuided,
  coachGuided;

  String get dbValue => switch (this) {
    CoachingMode.selfGuided  => 'self_guided',
    CoachingMode.aiGuided    => 'ai_guided',
    CoachingMode.coachGuided => 'coach_guided',
  };

  String get displayName => switch (this) {
    CoachingMode.selfGuided  => 'Self Guided',
    CoachingMode.aiGuided    => 'AI Guided',
    CoachingMode.coachGuided => 'Coach Guided',
  };

  String get description => switch (this) {
    CoachingMode.selfGuided  =>
        'Structured workouts, nutrition tracking, and habits without a coach.',
    CoachingMode.aiGuided    =>
        'AI-powered plans, progress reviews, and accountability reminders.',
    CoachingMode.coachGuided =>
        'A real human coach manages your programming and keeps you accountable.',
  };

  static CoachingMode fromDb(String? value) => switch (value) {
    'ai_guided'     => CoachingMode.aiGuided,
    'coach_guided'  => CoachingMode.coachGuided,
    _               => CoachingMode.selfGuided,
  };
}

// Mutable notifier — allows mode switching from settings
class CoachingModeNotifier extends StateNotifier<AsyncValue<CoachingMode>> {
  CoachingModeNotifier(this._ref, this._userId)
      : super(const AsyncValue.loading()) {
    _load();
  }

  final Ref _ref;
  final String _userId;

  /// The member this state is of is still the one signed in. The plan RPCs
  /// rebuild or deactivate the plan of whoever is signed in, so this is asked
  /// right before each step (P0-FL-59e).
  bool get _isOwnerSignedIn =>
      Supabase.instance.client.auth.currentUser?.id == _userId;

  // M32 · B6BF1-R9: overlapping saves. Each setMode rolled a failure back to
  // the state IT saw at its start: an older failure put the mode from before
  // it over a newer save still out (which, landing, set nothing again), and a
  // newer failure put back an older save's optimistic mode that never saved.
  /// The mode the database was last confirmed to hold: the one read, then
  /// each confirmed write, in start order ([_confirmedBy]).
  AsyncValue<CoachingMode> _confirmed = const AsyncValue.loading();
  /// The start serial of the write [_confirmed] came from (0: the read).
  int _confirmedBy = 0;
  /// setMode starts, numbered from 1.
  int _started = 0;
  /// Start serials of the mode writes not yet answered.
  final _out = <int>{};

  /// Save [by] is answered ([saved]: its mode, when it was written). Returns
  /// the state to show now: the last confirmed mode; null to leave the state
  /// alone — replaced, a newer save still out (its optimistic mode stays
  /// shown), or that mode already shown.
  AsyncValue<CoachingMode>? _settle(int by, CoachingMode? saved) {
    _out.remove(by);
    if (saved != null && by > _confirmedBy) {
      _confirmed = AsyncValue.data(saved);
      _confirmedBy = by;
    }
    if (!mounted || _out.any((o) => o > by)) return null;
    final shown = state;
    final target = _confirmed;
    if (shown is AsyncData<CoachingMode> &&
        target is AsyncData<CoachingMode> &&
        shown.value == target.value) {
      return null;
    }
    return target;
  }

  Future<void> _load() async {
    if (_userId.isEmpty) {
      state = const AsyncValue.data(CoachingMode.selfGuided);
      return;
    }
    try {
      final data = await Supabase.instance.client
          .from('user_profiles')
          .select('coaching_mode')
          .eq('id', _userId)
          .maybeSingle();
      if (!mounted) return; // replaced meanwhile (another account signed in)
      state = AsyncValue.data(
          CoachingMode.fromDb(data?['coaching_mode'] as String?));
      if (_confirmedBy == 0) _confirmed = state;
    } catch (e, st) {
      if (mounted) state = AsyncValue.error(e, st);
      if (_confirmedBy == 0) _confirmed = AsyncValue.error(e, st);
    }
  }

  /// Persists the coaching mode. Throws on failure (including a 0-row write,
  /// which means RLS/id mismatch silently dropped the update) so the caller can
  /// surface it instead of the change quietly reverting on next load.
  /// M30 · WS-B (OD-M28-01 Option 6): [onWritten] is called once, as soon as
  /// the mode itself is written (the update returned its row), before the
  /// plan sync and the re-reads after it; never when the write failed.
  Future<void> setMode(CoachingMode mode, {void Function()? onWritten}) async {
    if (_userId.isEmpty) return;
    if (!mounted || !_isOwnerSignedIn) {
      final error = StateError('coaching mode: the signed-in account changed');
      reportError('CoachingModeNotifier.setMode.identity', error);
      throw error; // nothing was sent
    }
    final container = _ref.container; // M26 · W2 · SEC-04 R3: see the end
    final by = ++_started;
    _out.add(by);
    state = AsyncValue.data(mode); // optimistic update
    try {
      final rows = await Supabase.instance.client
          .from('user_profiles')
          .update({'coaching_mode': mode.dbValue})
          .eq('id', _userId)
          .select('id'); // returns the rows actually updated
      if ((rows as List).isEmpty) {
        throw StateError('coaching_mode update matched no row');
      }
    } catch (e) {
      // Rollback so the UI reflects reality: to the last CONFIRMED mode, and
      // only if no newer save is still out (M32 · B6BF1-R9).
      final prev = _settle(by, null);
      if (prev != null) state = prev;
      rethrow;
    }
    final saved = _settle(by, mode);
    if (saved != null) state = saved;
    onWritten?.call();
    // Another member signed in while the mode was being saved: the RPC below
    // would rebuild or deactivate THEIR plan.
    if (!_isOwnerSignedIn) {
      reportError('CoachingModeNotifier.setMode.identity',
          StateError('plan sync: the signed-in account changed'));
      return;
    }
    // Mode write succeeded — keep the generated plan in sync. This is secondary,
    // so a failure here must NOT roll back the (already saved) mode change.
    try {
      if (mode == CoachingMode.coachGuided) {
        await Supabase.instance.client.rpc('deactivate_self_generated_plan');
      } else {
        await Supabase.instance.client.rpc('generate_client_plan');
      }
    } catch (e, st) {
      // Plan sync is best-effort: recorded, and the saved mode stands.
      reportError('CoachingModeNotifier.setMode.planSync', e, st);
    }
    // About to be replaced: re-read now, they would be read before the change
    // of account has reached them.
    if (mounted && !_isOwnerSignedIn) {
      reportError('CoachingModeNotifier.setMode.identity',
          StateError('re-reads: the signed-in account changed'));
      return;
    }
    // M26 · W2 · M25-SEC-04 (R3): replaced meanwhile. Another member signed
    // in: refreshForAccount does nothing (their generation reads its own).
    // The same member back (A -> B -> A): `if (!mounted) return` skipped
    // every re-read below, and A's new generation, which read them — and the
    // mode itself — before this write landed, kept them until a restart.
    final replaced = !mounted;

    // ── Single point of propagation ──────────────────────────────────────────
    // Every mode-derived view must reconverge to DB truth, not just Home (which
    // watches this notifier directly). These are cached resolvers that otherwise
    // stay stale until app restart — the recurring "subscription/plan shows the
    // old mode" bug. Centralised here so ANY caller of setMode gets full
    // propagation without each call-site maintaining its own invalidation list.
    //
    // NB: deliberately NOT invalidating currentUserProfileProvider — nothing
    // reads coaching_mode/membership_tier from it for display (the plan labels
    // come from clientPlanProvider), and yanking that heavy provider flickers
    // PaywallGate (which reads it for `isCoach`) and stalls active checkout.
    // M26 · W2: in [_userId]'s generation NOW (this notifier's while it is
    // mounted).
    refreshForAccount(container, _userId, (live) {
      live.invalidate(clientPlanProvider);          // server-resolved effective plan
      live.invalidate(assignedWorkoutsProvider);    // plan just regenerated/deactivated
      // `generate_client_plan` / `deactivate_self_generated_plan` also replace the
      // member's habits, nutrition targets and program assignment, and send no
      // notification — so the re-reads a coach's assignment triggers never ran.
      // Habits kept listing deactivated habits (and logging against them), and
      // Nutrition, Meals and the program kept the old plan. Same re-reads as the
      // notifications, from the one list that defines them.
      for (final type in const ['program_assigned', 'nutrition_assigned', 'habits_assigned']) {
        refreshForNotification(type, live.invalidate);
      }
      // M26 · W2: a replaced notifier's successor read the mode before this
      // write landed. This one holds the mode it set, and is not re-read.
      if (replaced) live.invalidate(coachingModeNotifierProvider);
    });
  }
}

final coachingModeNotifierProvider = StateNotifierProvider<
    CoachingModeNotifier, AsyncValue<CoachingMode>>((ref) {
  // By the id alone: a token refresh is the same member, not a new notifier.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  return CoachingModeNotifier(ref, uid ?? '');
});

/// The member's coaching mode as READ: null while it is being read, and after
/// a failed read.
///
/// M18 AW-5: [coachingModeProvider] falls back to Self Guided, which is right
/// for deciding what to offer but wrong for NAMING the mode: a Coach-Guided
/// member whose read failed (it is never retried by itself) was told "Self
/// Guided" on Profile and Settings, and Home drew the self-guided card (D4: a
/// read not answered is not an answer). The screens that name the mode, or
/// pick a card by it, read this.
final knownCoachingModeProvider = Provider<CoachingMode?>((ref) {
  final s = ref.watch(coachingModeNotifierProvider);
  return s.hasError ? null : s.valueOrNull;
});

/// The mode's name as drawn: '…' while unread, '—' when the read failed (as the
/// plan chip beside it, P0-FL-17).
String coachingModeLabel(AsyncValue<CoachingMode> s) =>
    s.hasError ? '—' : s.valueOrNull?.displayName ?? '…';

// Convenience read-only provider — defaults to selfGuided while loading
final coachingModeProvider = Provider<CoachingMode>((ref) =>
    ref.watch(coachingModeNotifierProvider).valueOrNull ??
    CoachingMode.selfGuided);
