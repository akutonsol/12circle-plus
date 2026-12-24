import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../data/models/workout_model.dart';
import '../data/workout_session_store.dart';
import '../domain/workout_day.dart' show sessionStartedAgo;
import '../domain/workout_provider.dart';
import 'widgets/section_load_failure.dart'
    show SectionLoadFailure, couldntMessage;

// ── UC10: Resume Incomplete Workout Banner ────────────────────────────────────
// Drop this widget anywhere in the home/train hub screen to show the prompt
// when a user has an in-progress workout session.
//
// Reads the same `activeSessionProvider` the Train hub uses, so both surfaces
// always name the same session, and resumes through the same binding helper so
// the Workout Zone opens on that session's workout rather than on whatever was
// last selected in memory.

class ResumeWorkoutBanner extends ConsumerStatefulWidget {
  const ResumeWorkoutBanner({super.key});
  @override
  ConsumerState<ResumeWorkoutBanner> createState() => _ResumeWorkoutBannerState();
}

class _ResumeWorkoutBannerState extends ConsumerState<ResumeWorkoutBanner> {
  /// The session discarded, and the one being discarded — by id, because this
  /// banner stays mounted when the account changes: one member's discard must
  /// not hide the next member's unfinished workout.
  String? _dismissedId;
  String? _discardingId;

  /// Whether [session] is the signed-in member's (P0-FL-59b). While B's lookup
  /// is in flight, and after it fails, the provider still holds A's session.
  bool _isMine(WorkoutSessionRecord session) =>
      session.userId == signedInNow(ref);

  /// Discards the in-progress session -- and hides the banner only once the
  /// server has it. It used to hide first and swallow a failed abandon: the
  /// session stayed in_progress (and a user may hold only one, so it blocked
  /// the next workout) while the banner said it was gone.
  Future<void> _dismiss(WorkoutSessionRecord session) async {
    if (_discardingId == session.id) return;
    if (!_isMine(session)) return _reportChanged('discarding a workout');
    final messenger = ScaffoldMessenger.maybeOf(context);
    // Outlives the banner: the discard can land after it is gone.
    final app = ProviderScope.containerOf(context, listen: false);
    setState(() => _discardingId = session.id);
    try {
      await ref.read(workoutSessionManagerProvider).abandonSession(session.id);
    } catch (e, st) {
      reportError('ResumeWorkoutBanner.discard', e, st);
      if (!mounted) return;
      setState(() => _discardingId = null);
      // Nothing is said to another member about this one's workout.
      if (!_isMine(session)) return;
      messenger?.showSnackBar(const SnackBar(
          content: Text("Couldn't discard the workout. It's still in progress — try again.")));
      return;
    }
    // Mission 17 · WK-4 · a discarded session counts against the Train hub's
    // DONE RATE, which nothing else re-reads; M18 · review_post PL-2: and its
    // kept sets toward PRs and progression. M25 · FIX5: for the member whose
    // session it was, in their generation's container now (A -> B -> A: not
    // this one, disposed); nothing for another account. M26 · W2 ·
    // M26-TRI-04: and the active session, which ran only `if (mounted …)`:
    // after A -> B -> A, A's new banner kept offering the discarded workout.
    refreshForAccount(app, session.userId, (live) {
      refreshAfterAbandoned(live);
      live.invalidate(activeSessionProvider);
    });
    if (!mounted || !_isMine(session)) return;
    setState(() {
      _discardingId = null;
      _dismissedId = session.id;
    });
  }

  void _reportChanged(String what) => reportError('ResumeWorkoutBanner',
      StateError('$what: the signed-in account changed'));

  Future<void> _resume(WorkoutSessionRecord session) async {
    if (!_isMine(session)) return _reportChanged('resuming a workout');
    final Workout? workout;
    try {
      workout = await bindSessionToSelectedWorkout(ref, session);
    } catch (e, st) {
      reportError('ResumeWorkoutBanner.resume', e, st);
      if (!mounted || !_isMine(session)) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(couldntMessage('open that workout', e))));
      return;
    }
    if (!mounted || !_isMine(session)) return;
    if (workout == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('That workout is no longer available.')));
      return;
    }
    context.push('/active-workout');
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(restoringUserIdProvider);
    final lookup = ref.watch(activeSessionProvider);
    // M18 · workout sweep A2: a failed lookup drew exactly what "no workout in
    // progress" draws (nothing), and was not recorded. Said in the banner's
    // place, with Try again, and recorded once when it settles — as the Train
    // hub does (P0-FL-40). Not for nobody signed in.
    ref.listen<AsyncValue<WorkoutSessionRecord?>>(activeSessionProvider,
        (previous, next) {
      final settled = next.hasError &&
          !next.isLoading &&
          (previous == null || previous.isLoading || !previous.hasError);
      if (settled && ref.read(restoringUserIdProvider) != null) {
        reportError(
            'ResumeWorkoutBanner.activeSession', next.error!, next.stackTrace);
      }
    });
    if (uid != null && lookup.hasError) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        child: SectionLoadFailure(
          what: 'your workout in progress',
          error: lookup.error,
          // A retry keeps the failure, busy, rather than blinking it away.
          busy: lookup.isLoading,
          onRetry: () => ref.invalidate(activeSessionProvider),
        ),
      );
    }
    final session = lookup.valueOrNull;
    if (session == null) return const SizedBox.shrink();
    // Another member's session (see [_isMine]), or one just discarded.
    if (session.userId != uid || session.id == _dismissedId) {
      return const SizedBox.shrink();
    }

    final workoutName =
        session.workoutTitle.isNotEmpty ? session.workoutTitle : 'Workout';

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF1A0F2E), Color(0xFF0F1A0F)],
          begin: Alignment.centerLeft, end: Alignment.centerRight,
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFA855F7).withValues(alpha: 0.5)),
        boxShadow: [BoxShadow(color: const Color(0xFFA855F7).withValues(alpha: 0.15), blurRadius: 20, spreadRadius: 2)],
      ),
      child: Row(children: [
        Container(
          width: 44, height: 44,
          decoration: BoxDecoration(
            color: const Color(0xFFA855F7).withValues(alpha: 0.2),
            shape: BoxShape.circle,
          ),
          child: const Icon(Icons.fitness_center_rounded, color: Color(0xFFA855F7), size: 22)),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Resume Workout?',
            style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
          // WK-7 · in the Train hub's words for the same session.
          Text('$workoutName • ${sessionStartedAgo(session.startedAt)}',
            style: const TextStyle(color: Color(0xFFCFC2D6), fontSize: 12)),
        ])),
        const SizedBox(width: 8),
        ElevatedButton(
          onPressed: () => _resume(session),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFFA855F7),
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            // The theme's minimumSize is full-width, which a Row cannot give.
            minimumSize: const Size(0, 32),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
          child: const Text('Resume', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
        ),
        const SizedBox(width: 4),
        // J7 · named for what it does (the app's own word: "Couldn't discard
        // the workout") and a 44 dp target; the glyph keeps its 18 dp size.
        // It was an unnamed IconButton with empty constraints: 18 x 18.
        IconButton(
          onPressed: () => _dismiss(session),
          tooltip: 'Discard workout',
          icon: const Icon(Icons.close_rounded, color: Color(0xFFCFC2D6), size: 18),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44)),
      ]),
    );
  }
}
