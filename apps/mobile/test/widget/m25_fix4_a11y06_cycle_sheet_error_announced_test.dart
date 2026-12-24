import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · FIX4 · M25-A11Y-06, the decision-free part (item4
// REVIEW_ITEM4_A11Y): when a Women's Health sheet's write failed, the line
// that said so ("Couldn't save — check your connection and try again.", or
// "There is no period in progress to end.") was a plain Text, not a live
// region, so a screen reader never announced it: the user's only signal.
//
// Now that existing line is a live region (as Coach Focus's inline errors
// are, coach_focus_section.dart `inlineError`). Nothing drawn changes, and no
// words change. The busy or disabled state while a write is out is the
// owner's (A11Y-06's OWNER part) and is NOT added.
//
// Harness: m24_i4_ea06_womens_health_load_failure_recorded_test's (the real
// screen, a fake CycleService). MOCKED.
// HOW TO SEE IT FAIL: womens_health_screen.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/A11Y-06_before.log).

class _Svc implements CycleService {
  bool failWrites = false;
  bool openPeriod = true;

  @override
  Future<Map<String, dynamic>?> getSettings() async => null;
  @override
  Future<void> saveSettings({int? cycleLength, int? periodLength}) async {}
  @override
  Future<List<Map<String, dynamic>>> getPeriods({int limit = 12}) async => [];
  @override
  Future<void> logPeriod({required DateTime start, DateTime? end}) async {
    if (failWrites) throw Exception('cycle_logs could not be written');
  }

  @override
  Future<bool> endCurrentPeriod(DateTime end) async => openPeriod;
  @override
  Future<void> logSymptoms({
    required DateTime date,
    required List<String> symptoms,
    int? energy,
    int? mood,
    String? flow,
    String? notes,
  }) async {
    if (failWrites) throw Exception('cycle_symptoms could not be written');
  }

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

  Future<void> pump(WidgetTester t, _Svc svc) async {
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(null),
      cycleServiceProvider.overrideWithValue(svc),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: WomensHealthScreen())));
    await t.pumpAndSettle();
  }

  /// The semantics node that carries [text], if any.
  SemanticsData? nodeOf(WidgetTester t, String text) {
    final f = find.bySemanticsLabel(text);
    if (f.evaluate().isEmpty) return null;
    return t.getSemantics(f).getSemanticsData();
  }

  testWidgets(
      'THE defect: a failed save in the period sheet is said in a live '
      'region (announced), with the same words', (t) async {
    final handle = t.ensureSemantics();
    await pump(t, _Svc()..failWrites = true);
    await t.tap(find.text('Log period'));
    await t.pumpAndSettle();
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(find.text(cycleSaveFailedMessage), findsOneWidget,
        reason: 'premise: the existing line is drawn');
    final node = nodeOf(t, cycleSaveFailedMessage);
    expect(node, isNotNull, reason: 'premise: it is in the semantics tree');
    expect(node!.flagsCollection.isLiveRegion, isTrue,
        reason: 'THE defect: a plain Text, never announced');
    expect(node.label, cycleSaveFailedMessage, reason: 'the same words');
    handle.dispose();
  });

  testWidgets('a refusal ("no period in progress") is announced too',
      (t) async {
    final handle = t.ensureSemantics();
    await pump(t, _Svc()..openPeriod = false);
    await t.tap(find.text('Log period'));
    await t.pumpAndSettle();
    await t.tap(find.text('Period ended'));
    await t.pumpAndSettle();
    expect(find.text(noOpenPeriodMessage), findsOneWidget, reason: 'premise');
    expect(
        nodeOf(t, noOpenPeriodMessage)!.flagsCollection.isLiveRegion, isTrue);
    handle.dispose();
  });

  testWidgets('the symptoms sheet\'s failure line is announced too', (t) async {
    final handle = t.ensureSemantics();
    await pump(t, _Svc()..failWrites = true);
    await t.tap(find.text('Log symptoms'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Save check-in'));
    await t.tap(find.text('Save check-in'));
    await t.pumpAndSettle();
    expect(nodeOf(t, cycleSaveFailedMessage)!.flagsCollection.isLiveRegion,
        isTrue);
    handle.dispose();
  });

  testWidgets(
      'control: no message, nothing announced; nothing drawn changes '
      '(no line until a write fails)', (t) async {
    final handle = t.ensureSemantics();
    await pump(t, _Svc());
    await t.tap(find.text('Log period'));
    await t.pumpAndSettle();
    expect(find.text(cycleSaveFailedMessage), findsNothing);
    expect(nodeOf(t, cycleSaveFailedMessage), isNull);
    handle.dispose();
  });
}
