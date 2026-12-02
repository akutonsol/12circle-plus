import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../coach/domain/coach_ecosystem_provider.dart' show todayScoreProvider;
import '../../scoring/domain/score_provider.dart' show cycleScoreOf;
import '../../scoring/presentation/score_screen.dart' show ScoreLoadFailed;

// DD-F4 (security & reliability run, 2026-12-02). Home's score card and the
// Wellness Pulse read their numbers with `valueOrNull ?? 0`, so a read still
// loading and a read that FAILED were both drawn as 0 points -- the member was
// told they had done nothing today. A genuine 0 (no row yet today) is still 0;
// a read that is not in is never a number.

/// What a score figure shows: the number once the read is in, `—` while it
/// loads or after it failed. A refresh that fails (an error with an older
/// value) is a failure too: the older figure is not shown as today's.
String shownPoints<T>(AsyncValue<T> read, int Function(T value) pick) =>
    read.hasError || !read.hasValue ? '—' : '${pick(read.requireValue)}';

/// The Wellness Pulse summary line for the cycle score.
String scoreSummaryLine(AsyncValue<Map<String, dynamic>?> read) {
  if (read.hasError) return "Couldn't load your score";
  if (!read.hasValue) return '—';
  final s = read.requireValue;
  final rank = s?['rank'] as String? ?? 'Bronze';
  final level = (s?['level'] as num?)?.toInt() ?? 1;
  return '${cycleScoreOf(s)} pts · $rank · Level $level';
}

/// Today's activity in the Wellness Pulse: [ready] once today's score is in,
/// a spinner while it loads, and a retry when the read failed.
class TodayActivityState extends ConsumerWidget {
  const TodayActivityState({super.key, required this.ready});

  /// Built only when today's score has been read.
  final WidgetBuilder ready;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final read = ref.watch(todayScoreProvider);
    if (read.hasError) {
      return ScoreLoadFailed(
        message: "Couldn't load today's activity.",
        onRetry: () => ref.invalidate(todayScoreProvider),
      );
    }
    if (!read.hasValue) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    return ready(context);
  }
}
