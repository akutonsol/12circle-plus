import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 18 · AW-13 · Women's Health: a failed read of recent check-ins is
// said, not shown as having none.
//
// _RecentSymptoms read `ref.watch(recentSymptomsProvider).valueOrNull ?? []`
// and drew nothing for an empty list. A failed read (getRecentSymptoms throws)
// was therefore the same as no check-ins: the RECENT CHECK-INS section was
// absent and nothing said it had failed — for a member with two weeks of
// check-ins (D4/F-15: unknown is never shown as none). It now draws the
// section heading with SectionLoadFailure('your recent check-ins') and a
// retry; none recorded is still nothing, as before.
//
// Harness: womens_health_write_failure_test's — the real screen, a fake
// CycleService. MOCKED. HOW TO SEE IT FAIL: womens_health_screen.dart from
// cplus-run/mission18/before_copies/sweepAW/ (failfirst/m18_aw13_*.log).

class _Svc implements CycleService {
  _Svc({this.failRecent = false, this.recent = const []});
  bool failRecent;
  List<Map<String, dynamic>> recent;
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
    return recent;
  }
}

Future<void> _pump(WidgetTester t, _Svc svc) async {
  await t.binding.setSurfaceSize(const Size(500, 2400));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(ProviderScope(
    overrides: [
      currentUserProvider.overrideWithValue(null),
      cycleServiceProvider.overrideWithValue(svc),
    ],
    child: const MaterialApp(home: WomensHealthScreen()),
  ));
  await t.pumpAndSettle();
}

const _rows = [
  {
    'log_date': '2026-12-05',
    'symptoms': ['Cramps', 'Fatigue'],
  },
];

void main() {
  testWidgets('a failed read is said, with a retry — not shown as none',
      (t) async {
    final svc = _Svc(failRecent: true);
    await _pump(t, svc);
    expect(find.textContaining("Couldn't load your recent check-ins"),
        findsOneWidget,
        reason: 'THE defect: a failed read hid the section, as if none');
    expect(find.text('RECENT CHECK-INS'), findsOneWidget);

    // The retry re-reads, and a read that now lands lists the check-ins.
    svc
      ..failRecent = false
      ..recent = _rows;
    final before = svc.recentReads;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(svc.recentReads, before + 1);
    expect(find.text('Cramps, Fatigue'), findsOneWidget);
    expect(find.textContaining("Couldn't load"), findsNothing);
  });

  testWidgets('control: none recorded is still nothing', (t) async {
    await _pump(t, _Svc());
    expect(find.text('RECENT CHECK-INS'), findsNothing);
    expect(find.textContaining("Couldn't load"), findsNothing);
  });

  testWidgets('control: recorded check-ins are listed', (t) async {
    await _pump(t, _Svc(recent: _rows));
    expect(find.text('RECENT CHECK-INS'), findsOneWidget);
    expect(find.text('Cramps, Fatigue'), findsOneWidget);
  });
}
