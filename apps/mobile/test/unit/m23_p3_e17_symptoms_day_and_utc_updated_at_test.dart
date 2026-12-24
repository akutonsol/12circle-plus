import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 23 · P3 · E-17 · Women's Health "today" and a zoned `updated_at`.
//
// * todaySymptomsProvider stays alive, and read `DateTime.now()` once: it did
//   not watch localDayProvider (moved on when the app comes back on another
//   day, as cycleStatusProvider has since M18 AW-2), so after a night away it
//   still held yesterday's check-in, and it read the device clock rather than
//   localNow(). It now watches the local day and asks for localNow()'s date.
// * saveSettings sent `updated_at` as `DateTime.now().toIso8601String()`: local
//   wall time with no zone, which the timestamptz column reads as UTC — off by
//   the member's offset. It is now sent as a UTC instant (`…Z`).
// (Neither has a consumer in lib/ today; both are latent.)
//
// Harness: (1) a ProviderContainer with a fake CycleService, the day from
// localDayClock and localDayProvider (as m18_cycle_follows_the_day_test);
// (2) the real CycleService over a fake PostgREST (MemberSwitchServer) that
// records the upsert. MOCKED.
// HOW TO SEE IT FAIL: cycle_provider.dart / cycle_service.dart as they were
// before this item (p3_impl/NU/logs/E-17_before.log).

class _Svc implements CycleService {
  final asked = <DateTime>[];

  @override
  Future<Map<String, dynamic>?> getSymptomsForDate(DateTime date) async {
    asked.add(date);
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group("today's symptoms follow the local day", () {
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

    DateTime day(DateTime t) => DateTime(t.year, t.month, t.day);

    test("it asks for localNow()'s date", () async {
      await c.read(todaySymptomsProvider.future);
      expect(svc.asked.map(day), [DateTime(2026, 12, 6)],
          reason: 'THE defect: it asked for the device clock (DateTime.now())');
    });

    test('the next morning it asks for the new day', () async {
      final sub = c.listen(todaySymptomsProvider, (_, __) {});
      addTearDown(sub.close);
      await c.read(todaySymptomsProvider.future);
      now = DateTime(2026, 12, 7, 7, 15);
      resume();
      await c.read(todaySymptomsProvider.future);
      expect(svc.asked.map(day).last, DateTime(2026, 12, 7),
          reason: "THE defect: yesterday's check-in after a night away");
    });

    test('control: within the same day it is not read again', () async {
      final sub = c.listen(todaySymptomsProvider, (_, __) {});
      addTearDown(sub.close);
      await c.read(todaySymptomsProvider.future);
      now = DateTime(2026, 12, 6, 23, 50);
      resume();
      await c.read(todaySymptomsProvider.future);
      expect(svc.asked, hasLength(1));
    });
  });

  group('cycle settings are stamped with a UTC instant', () {
    final server = MemberSwitchServer();

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await initTwoMemberSupabase(server);
    });

    setUp(() async {
      server.reset();
      await signInAs(memberA);
    });

    test('updated_at is sent with its zone (Z), at the moment of saving',
        () async {
      final before = DateTime.now().toUtc();
      await CycleService().saveSettings(cycleLength: 29, periodLength: 5);
      final after = DateTime.now().toUtc();
      final row = server.writes('cycle_settings').single.row;
      expect(row['avg_cycle_length'], 29, reason: 'premise: the upsert');
      final sent = row['updated_at'] as String;
      expect(sent, endsWith('Z'),
          reason: 'THE defect: zoneless local wall time, read by the '
              'timestamptz column as UTC');
      final at = DateTime.parse(sent);
      expect(at.isUtc, isTrue);
      expect(at.isBefore(before.subtract(const Duration(seconds: 1))), isFalse);
      expect(at.isAfter(after.add(const Duration(seconds: 1))), isFalse);
    });
  });
}
