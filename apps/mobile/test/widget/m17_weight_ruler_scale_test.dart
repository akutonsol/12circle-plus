import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-12 · the Log Weight ruler did not read what it showed.
// (Its evidence folders are named ux11: the ID was renumbered after UX-11,
// the dead-buttons finding, was found to be taken.)
//
// Its ticks are half a kilogram apart (a mid tick each kg, a labelled major
// tick each 5 kg), but its position was read and set at ONE kilogram a tick,
// and centred on the screen's middle rather than its own (the sheet is 40 dp
// narrower). So the line in the middle of the ruler stood over another weight
// than the big figure said — at 80 kg, over about "55" — a drag of one
// labelled 5 kg step moved the figure 10 kg, the second half of the ruler all
// read 250, and its last tick, 250, was not drawn. The ruler now reads and is
// set at its own scale, about its own middle, and ends on 250.
//
// What can be saved is unchanged: 30–250 kg, as m15_progress_log_sheets_input
// pins (the save check does not read the ruler). Only a scroll the member
// starts moves the weight: the ruler settling itself is not a choice.
//
// Harness: the real sheet, an injected row writer. MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission17/before_copies/ux11/ (failfirst/m17_ux11_prefix.log).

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
  final rows = <Map<String, dynamic>>[];

  Future<void> open(WidgetTester t, double kg) async {
    rows.clear();
    fitWindow(t, 390, 844, 1.0);
    await t.pumpWidget(_launcher(kg, rows));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
  }

  Finder ruler() => find.descendant(
      of: find.byType(LogWeightSheet),
      matching: find.byWidgetPredicate(
          (w) => w is ListView && w.scrollDirection == Axis.horizontal));

  /// The ruler's middle, where its line is drawn.
  double middle(WidgetTester t) => t.getRect(ruler()).center.dx;

  /// The labelled tick nearest the ruler's middle, and how far off it is.
  (String, double) labelAtLine(WidgetTester t) {
    final labels = find.descendant(
        of: ruler(),
        matching: find.byWidgetPredicate(
            (w) => w is Text && RegExp(r'^\d{2,3}$').hasMatch(w.data ?? '')));
    final mid = middle(t);
    String? best;
    var off = double.infinity;
    for (final e in labels.evaluate()) {
      final d = (t.getRect(find.byWidget(e.widget)).center.dx - mid).abs();
      if (d < off) {
        off = d;
        best = (e.widget as Text).data;
      }
    }
    return (best ?? 'none', off);
  }

  /// Drags the ruler by [dx] slowly, and lets go without a fling.
  Future<void> drag(WidgetTester t, double dx) async {
    // Beside the middle: the line drawn over it takes a touch there.
    final g = await t.startGesture(t.getCenter(ruler()) + const Offset(60, 0));
    // A drag counts from where it passes the touch slop: pass it first.
    await g.moveBy(Offset(dx.sign * kTouchSlop, 0));
    await t.pump(const Duration(milliseconds: 16));
    const steps = 20;
    for (var i = 0; i < steps; i++) {
      await g.moveBy(Offset(dx / steps, 0));
      await t.pump(const Duration(milliseconds: 16));
    }
    await t.pump(const Duration(milliseconds: 500));
    await g.up();
    await t.pumpAndSettle();
  }

  for (final kg in [80.0, 30.0, 125.0]) {
    testWidgets(
        'opened at ${kg.toInt()} kg, the line stands on "${kg.toInt()}"',
        (t) async {
      await open(t, kg);
      expect(find.text(kg.toStringAsFixed(1)), findsOneWidget,
          reason: 'premise: the figure');
      final (label, off) = labelAtLine(t);
      expect(label, '${kg.toInt()}',
          reason: 'THE defect: the line stood over another weight');
      expect(off, lessThan(1),
          reason: 'THE defect: beside the tick, not on it');
    });
  }

  /// The ruler's scroll position.
  ScrollPosition position(WidgetTester t) => t
      .state<ScrollableState>(
          find.descendant(of: ruler(), matching: find.byType(Scrollable)))
      .position;

  /// The weight the big figure shows.
  double figure(WidgetTester t) => double.parse(t
      .widgetList<Text>(find.byWidgetPredicate(
          (w) => w is Text && RegExp(r'^\d+\.\d$').hasMatch(w.data ?? '')))
      .single
      .data!);

  /// The weight under the line, read off the ticks: the nearest labelled
  /// tick, and the half-kilogram ticks (8 dp) between it and the line.
  double weightAtLine(WidgetTester t) {
    final labels = find.descendant(
        of: ruler(),
        matching: find.byWidgetPredicate(
            (w) => w is Text && RegExp(r'^\d{2,3}$').hasMatch(w.data ?? '')));
    final mid = middle(t);
    late Text nearest;
    var signed = double.infinity;
    for (final e in labels.evaluate()) {
      final d = t.getRect(find.byWidget(e.widget)).center.dx - mid;
      if (d.abs() < signed.abs()) {
        signed = d;
        nearest = e.widget as Text;
      }
    }
    // A label right of the line is a heavier weight than the line's.
    return double.parse(nearest.data!) - signed / 8 * 0.5;
  }

  testWidgets('a labelled step (10 ticks, 80 dp) is 5 kg: 1 kg per 16 dp',
      (t) async {
    await open(t, 80);
    final before = position(t).pixels;
    await drag(t, -80);
    final moved = position(t).pixels - before;
    expect(moved, greaterThan(60), reason: 'premise: the ruler moved');
    expect(figure(t), closeTo(80 + moved / 16, 0.05),
        reason: 'THE defect: the figure moved 1 kg per 8 dp, 10 kg a step');
  });

  testWidgets(
      'after a drag, the figure is the weight under the line, '
      'and is what is saved', (t) async {
    await open(t, 80);
    await drag(t, -24);
    expect(figure(t), isNot(80.0), reason: 'premise: it moved');
    expect(figure(t), closeTo(weightAtLine(t), 0.05),
        reason: 'THE defect: the line stood over another weight');
    final shown = figure(t);
    await t.ensureVisible(find.text('Save Entry'));
    await t.tap(find.text('Save Entry'));
    await t.pumpAndSettle();
    t.takeException(); // the points award has no Supabase here
    expect(rows.single['weight_kg'] as double, closeTo(shown, 0.05));
  });

  testWidgets('the far end is 250, drawn, and saved as 250', (t) async {
    await open(t, 240);
    await drag(t, -400);
    expect(find.text('250.0'), findsOneWidget);
    expect(labelAtLine(t).$1, '250', reason: 'THE defect: no 250 tick');
    await t.ensureVisible(find.text('Save Entry'));
    await t.tap(find.text('Save Entry'));
    await t.pumpAndSettle();
    t.takeException(); // the points award has no Supabase here
    expect(rows.single['weight_kg'], 250);
  });

  testWidgets('the near end is 30', (t) async {
    await open(t, 40);
    await drag(t, 400);
    expect(find.text('30.0'), findsOneWidget);
    expect(labelAtLine(t).$1, '30');
  });

  // Found by the affected run: at the ruler's own scale, 300 kg opens past
  // its end, and the ruler settling back counted as the member moving it —
  // 300 became 250 unasked. Only a scroll the member starts moves the weight
  // (m15_progress_log_sheets_input_test then refuses 300 at Save, as before).
  testWidgets('a weight past the end, opened, is kept as it is', (t) async {
    await open(t, 300);
    expect(find.text('300.0'), findsOneWidget,
        reason: 'the ruler settling is not the member choosing 250');
  });

  testWidgets('a fling ends with the figure on the line', (t) async {
    await open(t, 80);
    // Beside the middle, as [drag].
    await t.flingFrom(
        t.getCenter(ruler()) + const Offset(60, 0), const Offset(-150, 0), 800);
    await t.pumpAndSettle();
    expect(figure(t), isNot(80.0), reason: 'premise: it moved');
    expect(figure(t), closeTo(weightAtLine(t), 0.05));
  });
}
