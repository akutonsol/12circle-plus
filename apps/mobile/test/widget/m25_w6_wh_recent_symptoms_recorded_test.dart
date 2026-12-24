import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · W6 · M24-X1-WH-SYMPTOMS (results.json _backlog_add #8): a
// failed read of Women's Health's recent check-ins was said (M18 AW-13's
// SectionLoadFailure, with a retry) but recorded nowhere. Its sibling
// cycleStatusProvider records its failure since M24 EA-I4-06.
//
// Now recentSymptomsProvider records it, once per failed read (in the
// provider body, not the screen's build), under 'recentSymptomsProvider', and
// passes it on unchanged: what the screen says is unchanged.
//
// Harness: m24_i4_ea06_womens_health_load_failure_recorded_test's (the real
// screen, a fake CycleService). MOCKED.
// HOW TO SEE IT FAIL: cycle_provider.dart from
// cplus-run/mission25/impl/W6/before/ (logs/WH-SYMPTOMS_before.log).

class _Svc implements CycleService {
  bool failRecent = false;
  int recentReads = 0;

  @override
  Future<Map<String, dynamic>?> getSettings() async => null;
  @override
  Future<void> saveSettings({int? cycleLength, int? periodLength}) async {}
  @override
  Future<List<Map<String, dynamic>>> getPeriods({int limit = 12}) async => [];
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
  Future<List<Map<String, dynamic>>> getRecentSymptoms({int limit = 14}) async {
    recentReads++;
    if (failRecent) throw Exception('cycle_symptoms could not be read');
    return [
      {
        'log_date': '2026-12-09',
        'symptoms': ['Cramps']
      }
    ];
  }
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

  testWidgets(
      'THE defect: a failed recent check-ins read is recorded, once, as '
      'recentSymptomsProvider — and the screen says what it said', (t) async {
    final svc = _Svc()..failRecent = true;
    await pump(t, svc);
    expect(find.byType(SectionLoadFailure), findsOneWidget,
        reason: 'premise: the existing failure state, unchanged');
    expect(origins(), ['recentSymptomsProvider'],
        reason: 'THE defect: the failure was never recorded');
    expect(reported.single.error.toString(), contains('could not be read'),
        reason: 'the failure itself is what is recorded');
  });

  testWidgets(
      'once per failure, not per rebuild; a retry that fails again is a '
      'second record, and one that lands records nothing', (t) async {
    final svc = _Svc()..failRecent = true;
    await pump(t, svc);
    expect(origins(), ['recentSymptomsProvider']);
    final reads = svc.recentReads;
    await t.binding.setSurfaceSize(const Size(600, 2400));
    await t.pumpAndSettle();
    // M25 · FIX6 · M25-FIN-08(c): the resize alone need not rebuild the
    // section that watches the read; it is now rebuilt for certain (a record
    // made in its build would then be made again), and that it was is a
    // premise.
    final shown = t.widget(find.byType(SectionLoadFailure));
    final section = find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_RecentSymptoms');
    expect(section, findsOneWidget, reason: 'premise: the section');
    t.element(section).markNeedsBuild();
    await t.pumpAndSettle();
    expect(identical(t.widget(find.byType(SectionLoadFailure)), shown), isFalse,
        reason: 'premise: the section was built again');
    expect(svc.recentReads, reads, reason: 'premise: no new read');
    expect(origins(), ['recentSymptomsProvider'],
        reason: 'one failure, one record');

    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(origins(), ['recentSymptomsProvider', 'recentSymptomsProvider']);

    svc.failRecent = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.byType(SectionLoadFailure), findsNothing);
    expect(find.text('Cramps'), findsOneWidget);
    expect(origins(), hasLength(2),
        reason: 'a read that lands is not recorded');
  });

  testWidgets('control: a read that lands records nothing', (t) async {
    await pump(t, _Svc());
    expect(find.text('Cramps'), findsOneWidget);
    expect(reported, isEmpty);
  });
}
