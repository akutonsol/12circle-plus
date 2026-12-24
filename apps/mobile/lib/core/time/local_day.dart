import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Mission 18 · CL-9 · the member's local calendar day, for reads labelled
/// "today".
///
/// A read of today's figures made once (a provider that stays alive) kept
/// yesterday's after midnight: an app left in the background overnight showed
/// yesterday's nutrition totals on Meals beside today's empty meal list
/// (which is read by date). [localDayProvider] changes when the day has, and
/// what is "today's" watches it. It is checked when the app comes back to the
/// foreground ([LocalDayFollower], at the app root) — the overnight case. An
/// app kept in the foreground across midnight is not followed (no timer runs
/// for it); it catches up on its next resume.

/// Where "now" comes from: for tests only.
@visibleForTesting
DateTime Function() localDayClock = DateTime.now;

/// Now, from [localDayClock]: what app code reads (the clock itself is for
/// tests to set).
DateTime localNow() => localDayClock();

/// [t]'s local calendar day (midnight).
DateTime localDayOf(DateTime t) => DateTime(t.year, t.month, t.day);

/// Monday 00:00 of [t]'s local week, by the calendar.
///
/// M18 · WEEK: seven sites stepped back `Duration(days: weekday - 1)`, which
/// is 24-hour units: late on the Sunday the clocks go back (2026-11-01 in New
/// York, from 23:00) that lands on TUESDAY, so the week lost its Monday.
DateTime localWeekStart(DateTime t) =>
    DateTime(t.year, t.month, t.day - (t.weekday - 1));

final localDayProvider =
    StateProvider<DateTime>((ref) => localDayOf(localDayClock()));

/// Moves [localDayProvider] on when the app returns to the foreground on
/// another day. Nothing changes on a resume the same day.
class LocalDayFollower extends ConsumerStatefulWidget {
  const LocalDayFollower({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<LocalDayFollower> createState() => _LocalDayFollowerState();
}

class _LocalDayFollowerState extends ConsumerState<LocalDayFollower>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final today = localDayOf(localDayClock());
    final day = ref.read(localDayProvider.notifier);
    if (day.state != today) day.state = today;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
