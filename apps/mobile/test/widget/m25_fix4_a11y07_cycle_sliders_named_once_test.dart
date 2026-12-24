import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · FIX4 · M25-A11Y-07, the decision-free part (item4
// REVIEW_ITEM4_A11Y): the Women's Health check-in's Energy and Mood sliders.
//
// Each slider was a node of its own with no name ("Energy" / "Mood" was a
// separate text node beside it), so adjusting it said "4/5" without saying
// which slider; and the visible "x/5" beside it was a third node with the
// same words as the slider's value, so linear navigation read the value
// twice.
//
// Now each row is one node: named by its existing visible label, its value
// the slider's (unchanged), the visible "x/5" excluded from semantics (still
// drawn). Nothing drawn changes. The value's wording ("3/5" rather than, say,
// "3 of 5") is the owner's (A11Y-07's OWNER part) and is unchanged.
//
// Residual, recorded: the Slider's own `label` (its value-indicator bubble,
// drawn while it is dragged) is also its semantic label in Flutter 3.44
// (slider.dart `config.label = label`), so the node's label is "Energy" and
// then the bare figure ("Energy\n2"). Removing it would change the drag
// bubble (visible); it goes with the owner's wording question.
//
// Harness: m25_w6_ea09_slider_semantic_values_test's Women's Health (the
// real screen, a fake CycleService). MOCKED.
// HOW TO SEE IT FAIL: womens_health_screen.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/A11Y-07_before.log).

class _Cycle implements CycleService {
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
  Future<Map<String, dynamic>?> getSymptomsForDate(DateTime date) async =>
      {'symptoms': <String>[], 'energy': 2, 'mood': 4};
  @override
  Future<List<Map<String, dynamic>>> getRecentSymptoms(
          {int limit = 14}) async =>
      [];
}

/// The node a slider's semantics end up in.
SemanticsNode _slider(WidgetTester t, int at) => t.getSemantics(find.descendant(
    of: find.byType(Slider).at(at),
    matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')));

void main() {
  Future<void> openCheckIn(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(null),
      cycleServiceProvider.overrideWithValue(_Cycle()),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: WomensHealthScreen())));
    await t.pumpAndSettle();
    await t.tap(find.text('Log symptoms'));
    await t.pumpAndSettle();
    expect(find.text('2/5'), findsOneWidget, reason: 'premise: drawn');
    expect(find.text('4/5'), findsOneWidget, reason: 'premise: drawn');
  }

  /// Every node a screen reader visits whose label or value is exactly [s].
  /// A node merged into its parent is not visited on its own: its words are
  /// its parent's (what the platform is sent).
  List<SemanticsData> nodesSaying(WidgetTester t, String s) {
    final out = <SemanticsData>[];
    bool visit(SemanticsNode n) {
      final d = n.getSemanticsData();
      if (!n.isMergedIntoParent && (d.label == s || d.value == s)) out.add(d);
      n.visitChildren(visit);
      return true;
    }

    visit(_slider(t, 0).owner!.rootSemanticsNode!);
    return out;
  }

  testWidgets(
      'THE defect: each slider is named by its visible label ("Energy", '
      '"Mood"), its value unchanged', (t) async {
    final handle = t.ensureSemantics();
    await openCheckIn(t);
    final energy = _slider(t, 0).getSemanticsData();
    final mood = _slider(t, 1).getSemanticsData();
    expect(energy.value, '2/5', reason: 'premise: the value, unchanged');
    expect(mood.value, '4/5');
    expect(energy.label.split('\n').first, 'Energy',
        reason: 'THE defect: the slider had no name');
    expect(mood.label.split('\n').first, 'Mood');
    expect(energy.flagsCollection.isSlider, isTrue, reason: 'still a slider');
    expect(energy.hasAction(SemanticsAction.increase), isTrue,
        reason: 'still adjustable');
    expect(energy.increasedValue, '3/5');
    handle.dispose();
  });

  testWidgets(
      'THE defect: the value is in the tree once — the drawn "x/5" beside '
      'the slider is not a second node', (t) async {
    final handle = t.ensureSemantics();
    await openCheckIn(t);
    expect(nodesSaying(t, '2/5'), hasLength(1),
        reason: 'THE defect: the slider\'s value AND the visible text');
    expect(nodesSaying(t, '4/5'), hasLength(1));
    expect(nodesSaying(t, 'Energy'), isEmpty,
        reason: 'the label is the slider\'s name, not a node of its own');
    // Nor in the slider's own words: the drawn "x/5" is not read with its
    // name either (mutant a11y07_duplicate_value_read survived without this).
    expect(_slider(t, 0).getSemanticsData().label.split('\n'),
        isNot(contains('2/5')));
    expect(_slider(t, 1).getSemanticsData().label.split('\n'),
        isNot(contains('4/5')));
    handle.dispose();
  });

  testWidgets('control: a step still moves the value said and drawn',
      (t) async {
    final handle = t.ensureSemantics();
    await openCheckIn(t);
    final n = _slider(t, 0);
    n.owner!.performAction(n.id, SemanticsAction.increase);
    await t.pumpAndSettle();
    expect(find.text('3/5'), findsOneWidget);
    expect(_slider(t, 0).getSemanticsData().value, '3/5');
    handle.dispose();
  });
}
