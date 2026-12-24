import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart'
    show overviewTodayLogsProvider;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// Mission 18 · CL-9 (completeness sweep, P2): today's nutrition totals, a
// provider that stays alive, worked out "today" once. An app left in the
// background overnight reopened Meals on yesterday's calories and macros (and
// the coach-target card built on them) beside today's empty meal list, which
// is read by date, until the member logged something. They are now read again
// when the app comes back on another day (`localDayProvider`, moved on by
// `LocalDayFollower` at the app root).
//
// Harness: the REAL app root (CircleFitnessRoot → AccountScope →
// CircleFitnessApp) on the fake server; the nutrition service is a fake that
// counts today's reads; the day comes from `localDayClock`. MOCKED.
// NOT FAIL-FIRST: the day seam is new, so this file does not compile on the
// pre-fix code. What shows it would catch the defect: two mutants
// (failfirst/m18_cl9_mutant_*.log): the totals not watching the day, and the
// follower not mounted at the app root.

final _server = AccountServer();
final _realtime = FakeRealtime();

class _Svc extends Fake implements NutritionService {
  int todayReads = 0;
  @override
  Future<Map<String, double>> getTodayTotals() async {
    todayReads++;
    return {'calories': 100.0 * todayReads, 'protein': 0, 'carbs': 0, 'fat': 0};
  }

  int logsReads = 0;
  @override
  Future<List<Map<String, dynamic>>> getTodayLogs() async {
    logsReads++;
    return [
      {'id': 'meal-$logsReads', 'food_name': 'Meal $logsReads'}
    ];
  }
}

void main() {
  late _Svc svc;
  var now = DateTime(2026, 12, 6, 22, 30);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    now = DateTime(2026, 12, 6, 22, 30);
    localDayClock = () => now;
    addTearDown(() => localDayClock = DateTime.now);
    _server.rows['user_profiles:$acctA'] = [
      {
        'id': acctA,
        'role': 'client',
        'onboarding_complete': true,
        'first_name': 'Alba',
        'last_name': 'L',
        'coaching_mode': 'coach_guided',
        'created_at': '2026-01-02T10:00:00Z',
      }
    ];
  });

  /// The app's own container (the account generation's).
  ProviderContainer container(WidgetTester t) =>
      ProviderScope.containerOf(t.element(find.byType(MaterialApp).first),
          listen: false);

  Future<void> resume(WidgetTester t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    // supabase_flutter restarts gotrue's 10 s auto-refresh ticker on resume;
    // inside the fake clock it would outlive the test.
    Supabase.instance.client.auth.stopAutoRefresh();
    await settleApp(t, 10);
  }

  testWidgets(
      "back on another day, today's totals are read again (yesterday's were "
      'kept)', (t) async {
    svc = _Svc();
    await mountApp(t,
        as: acctA,
        at: '/settings',
        overrides: [nutritionServiceProvider.overrideWithValue(svc)]);
    final c = container(t);
    final sub = c.listen(todayNutritionProvider, (_, __) {});
    addTearDown(sub.close);
    await settleApp(t, 10);
    expect(svc.todayReads, 1, reason: 'premise: read once on open');
    expect(c.read(todayNutritionProvider).valueOrNull?['calories'], 100);

    now = DateTime(2026, 12, 6, 23, 50);
    await resume(t);
    expect(svc.todayReads, 1, reason: 'control: the same day reads nothing');

    now = DateTime(2026, 12, 7, 7, 15); // the next morning
    await resume(t);
    expect(svc.todayReads, 2,
        reason: "THE defect: yesterday's totals were kept as today's");
    expect(c.read(todayNutritionProvider).valueOrNull?['calories'], 200,
        reason: "today's read is the one shown");
    await unmountApp(t, _server);
  });

  // M18 · review_post PL-1: the Nutrition overview's "Today's Meals" list sits
  // beside those totals. After CL-9 the totals moved to the new day and the
  // list stayed on yesterday's meals. Listened to in the app's container, as
  // the screen does (the screen itself is behind PaywallGate).
  // HOW TO SEE IT FAIL: failfirst/m18_post_pl1_mutant_no_watch.log.
  testWidgets(
      "back on another day, the overview's meal list is read again with the "
      'totals', (t) async {
    svc = _Svc();
    await mountApp(t,
        as: acctA,
        at: '/settings',
        overrides: [nutritionServiceProvider.overrideWithValue(svc)]);
    final c = container(t);
    final logs = c.listen(overviewTodayLogsProvider, (_, __) {});
    addTearDown(logs.close);
    final totals = c.listen(todayNutritionProvider, (_, __) {});
    addTearDown(totals.close);
    await settleApp(t, 10);
    expect(svc.logsReads, 1, reason: 'premise: read once on open');

    now = DateTime(2026, 12, 6, 23, 50);
    await resume(t);
    expect(svc.logsReads, 1, reason: 'control: the same day reads nothing');

    now = DateTime(2026, 12, 7, 7, 15);
    await resume(t);
    expect(svc.todayReads, 2, reason: 'premise: the totals moved (CL-9)');
    expect(svc.logsReads, 2,
        reason: "THE defect: yesterday's meals listed beside today's totals");
    expect(
        c.read(overviewTodayLogsProvider).valueOrNull?.single['id'], 'meal-2');
    await unmountApp(t, _server);
  });
}
