import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_test/flutter_test.dart';

// Mission 26 · W4 · M26-TRI-03 (TRIAGE_M26 §5, P2 a11y): in the Log Weight
// sheet (progress_screen.dart, `LogWeightSheet`), the weight is set only by
// dragging the ruler (`_RulerSlider`). Its `_onScroll` moves the weight only
// for a scroll the member starts with a drag (`_isScrolling = n.dragDetails
// != null`), so a screen reader's scroll did nothing, and the ruler said
// nothing it could be adjusted by: a screen-reader member could only save
// the weight the sheet opened on.
//
// The ruler is now a slider to a screen reader: its value is the weight the
// sheet draws (the figure and its unit, `_FigureWithUnit`: "80.0 kg", or
// "176.4 lbs" in LBS), and increase / decrease move it by one tick
// (`_kgPerTick`, 0.5 kg) within the ruler's ends (30–250 kg), and the ruler
// with it. No new word: the drawn figure and the drawn unit only.
//
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission26/impl/W4/before/ (logs/TRI03_before.log).

Widget _launcher(double kg, List<Map<String, dynamic>> rows) => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showModalBottomSheet(
              context: ctx,
              isScrollControlled: true,
              builder: (_) => LogWeightSheet(
                initialKg: kg,
                onSaved: () {},
                writeRow: (table, row) async => rows.add(row),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

void main() {
  Future<List<Map<String, dynamic>>> open(WidgetTester t, double kg) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final rows = <Map<String, dynamic>>[];
    await t.pumpWidget(_launcher(kg, rows));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    return rows;
  }

  /// Every node that says it is a slider.
  List<SemanticsNode> sliders() => find.semantics
      .byPredicate((n) => n.flagsCollection.isSlider)
      .evaluate()
      .toList();

  /// The ruler's node: the sheet's one slider.
  SemanticsNode ruler() {
    final all = sliders();
    expect(all, hasLength(1),
        reason: 'THE defect (M26-TRI-03): the ruler was no slider to a '
            'screen reader; it could not be adjusted');
    return all.single;
  }

  final rulerFinder =
      find.semantics.byPredicate((n) => n.flagsCollection.isSlider);

  /// The ruler's scroll position, in kg (the line stands over this weight).
  double rulerKg(WidgetTester t) {
    final list = t.widget<ListView>(find.descendant(
        of: find.byType(LogWeightSheet), matching: find.byType(ListView)));
    return list.controller!.offset / 8.0 * 0.5 + 30.0;
  }

  Future<void> save(WidgetTester t) async {
    await t.ensureVisible(find.text('Save Entry'));
    await t.tap(find.text('Save Entry'));
    await t.pumpAndSettle();
  }

  testWidgets(
      'THE defect: the ruler says the weight drawn, and its next and '
      'previous ticks', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, 80.0);
    expect(find.text('80.0'), findsOneWidget, reason: 'premise: drawn');
    final node = ruler();
    final data = node.getSemanticsData();
    expect(data.value, '80.0 kg');
    expect(data.increasedValue, '80.5 kg');
    expect(data.decreasedValue, '79.5 kg');
    expect(data.hasAction(SemanticsAction.increase), isTrue);
    expect(data.hasAction(SemanticsAction.decrease), isTrue);
    semantics.dispose();
  });

  testWidgets(
      'THE defect: increase and decrease move the weight by one tick, and '
      'the ruler with it; the weight saved is the one said', (t) async {
    final semantics = t.ensureSemantics();
    final rows = await open(t, 80.0);
    ruler();
    t.semantics.increase(rulerFinder);
    await t.pumpAndSettle();
    expect(find.text('80.5'), findsOneWidget,
        reason: 'the figure drawn moved up a tick');
    expect(ruler().getSemanticsData().value, '80.5 kg');
    expect(rulerKg(t), closeTo(80.5, 1e-9), reason: 'and the ruler with it');
    t.semantics.decrease(rulerFinder);
    await t.pumpAndSettle();
    t.semantics.decrease(rulerFinder);
    await t.pumpAndSettle();
    expect(find.text('79.5'), findsOneWidget);
    expect(ruler().getSemanticsData().value, '79.5 kg');
    expect(rulerKg(t), closeTo(79.5, 1e-9));
    await save(t);
    expect(rows.single['weight_kg'], 79.5,
        reason: 'the weight chosen without a drag is the one saved');
    semantics.dispose();
  });

  testWidgets('THE defect: in LBS the ruler says the lbs figure drawn',
      (t) async {
    final semantics = t.ensureSemantics();
    final rows = await open(t, 80.0);
    await t.tap(find.text('LBS'));
    await t.pumpAndSettle();
    expect(find.text('176.4'), findsOneWidget, reason: 'premise: drawn');
    expect(find.text('lbs'), findsOneWidget, reason: 'premise: drawn');
    var data = ruler().getSemanticsData();
    expect(data.value, '176.4 lbs');
    expect(data.increasedValue, '177.5 lbs'); // 80.5 kg
    expect(data.decreasedValue, '175.3 lbs'); // 79.5 kg
    t.semantics.increase(rulerFinder);
    await t.pumpAndSettle();
    expect(find.text('177.5'), findsOneWidget);
    data = ruler().getSemanticsData();
    expect(data.value, '177.5 lbs');
    // M26 · FOLLOW2 · REVIEW_W4 F10: and the weight saved is the one said,
    // stored in kg (177.5 lbs is 80.5 kg).
    await save(t);
    expect(rows.single['weight_kg'], 80.5);
    semantics.dispose();
  });

  testWidgets(
      'THE defect: at the top end only decrease is offered; nothing goes '
      'past 250 kg', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, 250.0);
    var data = ruler().getSemanticsData();
    expect(data.value, '250.0 kg');
    expect(data.hasAction(SemanticsAction.increase), isFalse,
        reason: 'the ruler ends at 250 kg');
    expect(data.hasAction(SemanticsAction.decrease), isTrue);
    t.semantics.decrease(rulerFinder);
    await t.pumpAndSettle();
    data = ruler().getSemanticsData();
    expect(data.value, '249.5 kg');
    expect(find.text('249.5'), findsOneWidget);
    t.semantics.increase(rulerFinder);
    await t.pumpAndSettle();
    data = ruler().getSemanticsData();
    expect(data.value, '250.0 kg');
    expect(data.hasAction(SemanticsAction.increase), isFalse);
    semantics.dispose();
  });

  testWidgets(
      'THE defect: at the bottom end only increase is offered; nothing goes '
      'under 30 kg', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, 30.0);
    var data = ruler().getSemanticsData();
    expect(data.value, '30.0 kg');
    expect(data.hasAction(SemanticsAction.decrease), isFalse,
        reason: 'the ruler starts at 30 kg');
    t.semantics.increase(rulerFinder);
    await t.pumpAndSettle();
    data = ruler().getSemanticsData();
    expect(data.value, '30.5 kg');
    expect(data.hasAction(SemanticsAction.decrease), isTrue);
    t.semantics.decrease(rulerFinder);
    await t.pumpAndSettle();
    expect(ruler().getSemanticsData().value, '30.0 kg');
    semantics.dispose();
  });

  testWidgets(
      'THE defect: opened under the ruler (no weight yet, 0 kg), increase '
      'brings it onto the ruler, at 30 kg', (t) async {
    final semantics = t.ensureSemantics();
    final rows = await open(t, 0);
    var data = ruler().getSemanticsData();
    expect(data.value, '0.0 kg', reason: 'the figure drawn');
    expect(data.hasAction(SemanticsAction.decrease), isFalse);
    expect(data.increasedValue, '30.0 kg');
    t.semantics.increase(rulerFinder);
    await t.pumpAndSettle();
    data = ruler().getSemanticsData();
    expect(data.value, '30.0 kg');
    expect(find.text('30.0'), findsOneWidget);
    await save(t);
    expect(rows.single['weight_kg'], 30.0);
    semantics.dispose();
  });

  testWidgets('control: a drag still sets the weight, as before', (t) async {
    final rows = await open(t, 80.0);
    final list = find.descendant(
        of: find.byType(LogWeightSheet), matching: find.byType(ListView));
    // Slowly, beside the middle (the line drawn over it takes a touch
    // there), past the touch slop first, and no fling: as
    // m17_weight_ruler_scale_test drags it.
    final g = await t.startGesture(t.getCenter(list) + const Offset(60, 0));
    await g.moveBy(const Offset(-kTouchSlop, 0));
    await t.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < 8; i++) {
      await g.moveBy(const Offset(-2, 0));
      await t.pump(const Duration(milliseconds: 16));
    }
    await t.pump(const Duration(milliseconds: 500));
    await g.up();
    await t.pumpAndSettle();
    final drawn = double.parse(t
        .widget<Text>(find.descendant(
            of: find.byType(LogWeightSheet),
            matching: find.textContaining(RegExp(r'^\d+\.\d$'))))
        .data!);
    expect(drawn, greaterThan(80.0), reason: 'the drag moved it up');
    await save(t);
    expect(rows.single['weight_kg'], drawn);
  });
}
