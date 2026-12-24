import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 4 · batch X1 · EA-I4-06 (REVIEW_I4_ERRORS_A11Y I4-06),
// the decision-free part: a failed Women's Health load is recorded.
//
// The screen shows "Could not load." when cycleStatusProvider fails (its
// settings or its latest-period read). Nothing recorded that failure: not the
// provider, not CycleService.getSettings/getPeriods, not the screen. It is now
// recorded through the app's convention for a provider's failed read
// (currentUserProfileProvider, clientRelationshipProvider…): reportError with
// the provider's name, then rethrow — so the screen still gets the error and
// still says exactly what it said.
//
// Recorded ONCE per failure: in the provider body, which runs once per read,
// not in the screen's build, which runs on every rebuild.
//
// NOT changed (owner, OD-M18-65): a retry on this failure, and its wording.
//
// Harness: womens_health_write_failure_test's — the real screen, a fake
// CycleService. MOCKED.
// HOW TO SEE IT FAIL: cycle_provider.dart from
// cplus-run/mission24/impl/I4_X1/before/.

class _Svc implements CycleService {
  bool failSettings = false;
  bool failPeriods = false;
  int settingsReads = 0;

  @override
  Future<Map<String, dynamic>?> getSettings() async {
    settingsReads++;
    if (failSettings) throw Exception('cycle_settings could not be read');
    return null;
  }

  @override
  Future<void> saveSettings({int? cycleLength, int? periodLength}) async {}
  @override
  Future<List<Map<String, dynamic>>> getPeriods({int limit = 12}) async {
    if (failPeriods) throw Exception('cycle_logs could not be read');
    return [];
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
  Future<Map<String, dynamic>?> getSymptomsForDate(DateTime date) async => null;
  @override
  Future<List<Map<String, dynamic>>> getRecentSymptoms(
          {int limit = 14}) async =>
      [];
}

void main() {
  final reported = <AppFailure>[];

  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> origins() => [for (final f in reported) f.origin];

  late ProviderContainer c;

  Future<void> pump(WidgetTester t, _Svc svc) async {
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(null),
      cycleServiceProvider.overrideWithValue(svc),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: WomensHealthScreen())));
    await t.pumpAndSettle();
  }

  for (final which in ['settings', 'periods']) {
    testWidgets(
        'THE defect: a failed $which read is recorded, once, as '
        'cycleStatusProvider — and the screen says what it said', (t) async {
      final svc = _Svc()
        ..failSettings = which == 'settings'
        ..failPeriods = which == 'periods';
      await pump(t, svc);
      expect(find.text('Could not load.'), findsOneWidget,
          reason: 'premise: the existing failure state, unchanged');
      expect(origins(), ['cycleStatusProvider'],
          reason: 'THE defect: the failure was never recorded');
      expect(reported.single.error.toString(), contains('could not be read'),
          reason: 'the failure itself is what is recorded');
    });
  }

  testWidgets(
      'once per failure, not per rebuild: the screen built again, left and '
      'opened again over the same failure records nothing more', (t) async {
    final svc = _Svc()..failSettings = true;
    await pump(t, svc);
    expect(origins(), ['cycleStatusProvider']);
    final reads = svc.settingsReads;

    // Rebuilt: a new MediaQuery (as a rotation or a text-size change).
    await t.binding.setSurfaceSize(const Size(600, 2400));
    await t.pumpAndSettle();
    // Left and opened again: the provider is kept alive, so its error is the
    // same one (the sticky state is OD-M18-65's, not changed here).
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: SizedBox())));
    await t.pumpAndSettle();
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: WomensHealthScreen())));
    await t.pumpAndSettle();
    expect(find.text('Could not load.'), findsOneWidget);
    expect(svc.settingsReads, reads, reason: 'premise: no new read');
    expect(origins(), ['cycleStatusProvider'],
        reason: 'one failure, one record');
  });

  testWidgets(
      'a second failure (the provider read again, e.g. after a save) is '
      'recorded again; a read that then lands records nothing', (t) async {
    final svc = _Svc()..failPeriods = true;
    await pump(t, svc);
    expect(origins(), ['cycleStatusProvider']);
    c.read(cycleRefreshProvider.notifier).state++;
    await t.pumpAndSettle();
    expect(origins(), ['cycleStatusProvider', 'cycleStatusProvider']);
    svc.failPeriods = false;
    c.read(cycleRefreshProvider.notifier).state++;
    await t.pumpAndSettle();
    expect(find.text('Could not load.'), findsNothing);
    expect(origins(), hasLength(2),
        reason: 'a read that lands is not recorded');
  });

  testWidgets('control: a load that lands records nothing', (t) async {
    await pump(t, _Svc());
    expect(find.text('Could not load.'), findsNothing);
    expect(reported, isEmpty);
  });
}
