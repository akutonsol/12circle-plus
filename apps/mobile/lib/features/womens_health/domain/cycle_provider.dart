import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/time/local_day.dart';
import '../../auth/domain/auth_provider.dart';
import '../../dashboard/domain/still_reading.dart' show accountLeft, signedInUid;
import '../data/cycle_service.dart';
import 'cycle_phase.dart';

final cycleServiceProvider = Provider<CycleService>((ref) => CycleService());

/// Bumped after a log/setting change to refresh everything.
final cycleRefreshProvider = StateProvider<int>((ref) => 0);

/// The computed current cycle status (phase, day, predictions) from the latest
/// period + the user's averages.
///
/// M18 · AW-2 (F-16): it stays alive, so it watches the local day and is
/// worked out again when the app comes back on another day (as CL-9's
/// todayNutritionProvider is) — not yesterday's cycle day after a night away.
/// Today itself is read from the clock when it is worked out (as CL-9 reads
/// its totals), so a re-read after midnight in an app left open is today's.
final cycleStatusProvider = FutureProvider<CycleStatus>((ref) async {
  ref.watch(currentUserProvider);
  ref.watch(cycleRefreshProvider);
  ref.watch(localDayProvider);
  final svc = ref.watch(cycleServiceProvider);
  final Map<String, dynamic>? settings;
  final List<Map<String, dynamic>> periods;
  try {
    settings = await svc.getSettings();
    periods = await svc.getPeriods(limit: 1);
  } catch (e, st) {
    // M24 · EA-I4-06: the screen's "Could not load." was never recorded. Here,
    // once per failed read (not per rebuild), and passed on unchanged.
    reportError('cycleStatusProvider', e, st);
    rethrow;
  }
  DateTime? lastStart;
  if (periods.isNotEmpty) {
    lastStart = DateTime.tryParse(periods.first['start_date'] as String? ?? '');
  }
  return computeCycleStatus(
    lastPeriodStart: lastStart,
    cycleLength: (settings?['avg_cycle_length'] as num?)?.toInt() ?? 28,
    periodLength: (settings?['avg_period_length'] as num?)?.toInt() ?? 5,
    now: localNow(),
  );
});

final recentSymptomsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider);
  ref.watch(cycleRefreshProvider);
  final svc = ref.watch(cycleServiceProvider);
  // M25 · FIX4 · M25-SEC-06: whose read this is, taken before it is asked for.
  final asked = signedInUid();
  try {
    return await svc.getRecentSymptoms();
  } catch (e, st) {
    // M25 · W6 · M24-X1-WH-SYMPTOMS: the screen said it (M18 AW-13) but it was
    // never recorded. Here, once per failed read, and passed on unchanged.
    // M25 · FIX4 · M25-SEC-06: not when the account changed or signed out
    // while it was out: that is not this account's outage.
    if (!accountLeft(asked)) reportError('recentSymptomsProvider', e, st);
    rethrow;
  }
});

/// M23 · E-17: as [cycleStatusProvider] (M18 AW-2), it watches the local day
/// and reads today from [localNow] — it stays alive, and held yesterday's
/// check-in after a night away.
final todaySymptomsProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  ref.watch(currentUserProvider);
  ref.watch(cycleRefreshProvider);
  ref.watch(localDayProvider);
  return ref.watch(cycleServiceProvider).getSymptomsForDate(localNow());
});
