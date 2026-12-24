import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 18 · AW-2 (Workstream F · F-16, second half) · the cycle status
// follows the local day.
//
// cycleStatusProvider is a provider that stays alive, and watched only the
// signed-in user and cycleRefreshProvider. It worked out "today" once, so after
// a night in the background Home's tile and Women's Health showed yesterday's
// cycle day ("Luteal · Day 27" on Day 28, "Next period in 2 days" when it is
// 1) until something was logged. It now watches localDayProvider (moved on by
// LocalDayFollower when the app comes back on another day, as CL-9's
// todayNutritionProvider does) and reads today from the clock when worked out.
// (todaySymptomsProvider has no consumer in lib/ — review_final FL-2 — so it is
// not changed.)
//
// Harness: a ProviderContainer with a fake CycleService; the day comes from
// localDayClock and localDayProvider. MOCKED. HOW TO SEE IT FAIL:
// cycle_provider.dart from cplus-run/mission18/before_copies/sweepAW/
// (failfirst/m18_aw2_*.log).

class _Svc implements CycleService {
  final asked = <DateTime>[];
  int periodReads = 0;

  @override
  Future<Map<String, dynamic>?> getSettings() async => null;
  @override
  Future<void> saveSettings({int? cycleLength, int? periodLength}) async {}
  @override
  Future<List<Map<String, dynamic>>> getPeriods({int limit = 12}) async {
    periodReads++;
    return [
      {'start_date': '2026-12-01'}
    ];
  }

  @override
  Future<void> logPeriod({required DateTime start, DateTime? end}) async {}
  @override
  Future<bool> endCurrentPeriod(DateTime end) async => true;
  @override
  Future<void> logSymptoms({
    required DateTime date,
    required List<String> symptoms,
    int? energy,
    int? mood,
    String? flow,
    String? notes,
  }) async {}
  @override
  Future<Map<String, dynamic>?> getSymptomsForDate(DateTime date) async {
    asked.add(date);
    return null;
  }

  @override
  Future<List<Map<String, dynamic>>> getRecentSymptoms(
          {int limit = 14}) async =>
      [];
}

void main() {
  late _Svc svc;
  late ProviderContainer c;
  var now = DateTime(2026, 12, 6, 22, 30);

  setUp(() {
    now = DateTime(2026, 12, 6, 22, 30);
    localDayClock = () => now;
    svc = _Svc();
    c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(null),
      cycleServiceProvider.overrideWithValue(svc),
    ]);
  });
  tearDown(() {
    c.dispose();
    localDayClock = DateTime.now;
  });

  // What LocalDayFollower does on resume: move the day only if it changed.
  void resume() {
    final today = localDayOf(localDayClock());
    final day = c.read(localDayProvider.notifier);
    if (day.state != today) day.state = today;
  }

  void nextMorning() {
    now = DateTime(2026, 12, 7, 7, 15);
    resume();
  }

  test('the cycle day moves on with the local day', () async {
    expect((await c.read(cycleStatusProvider.future)).cycleDay, 6,
        reason: 'premise: period started 1 Dec, today 6 Dec');
    nextMorning();
    final s = await c.read(cycleStatusProvider.future);
    expect(s.cycleDay, 7,
        reason: 'THE defect: yesterday\'s cycle day after a night away');
    expect(s.daysUntilNextPeriod, 22);
  });

  test('a re-read after midnight in an app left open (no resume) is today\'s',
      () async {
    // review_final FL-2: the day is taken from the clock when worked out, not
    // from the stored day (which moves only on resume).
    expect((await c.read(cycleStatusProvider.future)).cycleDay, 6);
    now = DateTime(2026, 12, 7, 0, 20); // past midnight, app still open
    c.read(cycleRefreshProvider.notifier).state++; // e.g. a log
    expect((await c.read(cycleStatusProvider.future)).cycleDay, 7);
  });

  test('control: within the same day nothing is re-read', () async {
    await c.read(cycleStatusProvider.future);
    now = DateTime(2026, 12, 6, 23, 50);
    resume();
    await c.read(cycleStatusProvider.future);
    expect(svc.periodReads, 1);
  });
}
