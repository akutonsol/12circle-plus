import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 17 · QAX-UI-01 / QAX-UI-02 · the Log Weight sheet's recorded
// overflows (registered OPEN, "layout owner", with a QA-only repro in
// tool/qa_exhaustion/progress_sheet_overflow_repro_test.dart).
//
//  * QAX-UI-01: the date pill and the LBS/KG toggle were a spaceBetween Row of
//    two unbounded pills: on a phone up to 414 dp wide the row overflowed and,
//    in a release build, the toggle was clipped.
//  * QAX-UI-02: each ruler tick is 8 dp wide; a major tick's label ("80")
//    wrapped a character per line inside it and overflowed the tick column.
//
// The sheet is checked over the fit matrix (4 phones × 4 text scales): no
// overflow, no text shrunk, both units on screen and whole. Control: at 1× on
// a 430 dp phone the date and the toggle share one row, as before.
//
// Harness: the real sheet, an injected row writer (as
// m17_progress_sheets_keyboard_test.dart). MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission17/before_copies/qaxui/ (failfirst/m17_qaxui_prefix.log).

Widget _launcher() => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showModalBottomSheet(
              context: ctx,
              isScrollControlled: true,
              builder: (_) => LogWeightSheet(
                initialKg: 80,
                onSaved: () {},
                writeRow: (table, row) async {},
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

void main() {
  Finder sheet() => find.byType(LogWeightSheet);

  Future<void> open(WidgetTester t) async {
    await t.pumpWidget(_launcher());
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: the weight sheet fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await open(t);
        expect(find.text('KG'), findsOneWidget, reason: 'premise: open');
        expect(overflowsIn(t, seen, sheet()), isEmpty,
            reason: 'THE defect: the date/unit row (QAX-UI-01) or a ruler '
                'tick (QAX-UI-02) overflowed');
        for (final unit in ['LBS', 'KG']) {
          await t.ensureVisible(find.text(unit));
          await t.pumpAndSettle();
          final r = t.getRect(find.text(unit));
          expect(r.left, greaterThanOrEqualTo(0), reason: '$unit whole');
          expect(r.right, lessThanOrEqualTo(w.toDouble()),
              reason: 'THE defect: $unit off the screen (clipped in release)');
        }
        expectTextNotShrunk(t, sheet(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, sheet());
      });
    }
  }

  testWidgets('a ruler label is on one line', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await open(t);
    // Whichever labels the ruler has built (where it is scrolled to is not
    // this item's subject).
    final labels = find.byWidgetPredicate(
        (w) => w is Text && RegExp(r'^\d{2,3}$').hasMatch(w.data ?? ''));
    expect(labels, findsWidgets, reason: 'premise: the ruler has labels');
    for (var i = 0; i < t.widgetList(labels).length; i++) {
      expectWholeOnOneLine(t, labels.at(i));
    }
  });

  testWidgets('control: at 1x on 430 dp the date and the toggle share a row',
      (t) async {
    fitWindow(t, 430, 932, 1.0);
    await open(t);
    final date = t.getRect(find.textContaining('Today, '));
    final kg = t.getRect(find.text('KG'));
    expect((date.center.dy - kg.center.dy).abs(), lessThan(2));
    expect(date.right, lessThan(kg.left));
  });

  testWidgets('the unit toggle still switches the figure', (t) async {
    fitWindow(t, 320, 568, 3.0);
    await open(t);
    await t.ensureVisible(find.text('LBS'));
    await t.tap(find.text('LBS'));
    await t.pumpAndSettle();
    expect(find.text('lbs'), findsOneWidget);
    expect(find.text('176.4'), findsOneWidget, reason: '80 kg in lbs');
  });

  // UX-21: the date and the unit toggle are at the two ends, as before.
  testWidgets(
      'control (UX-21): at 1x on 430 dp the toggle is at the right '
      'edge', (t) async {
    fitWindow(t, 430, 932, 1.0);
    await open(t);
    expectSpreadsReachTheEdge(t, sheet());
  });
}
