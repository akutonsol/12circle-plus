import 'package:circle_fitness/core/widgets/chip_strip.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-48 · ChipStrip: a strip of chips keeps its height at normal
// text and grows only as much as its text needs.
//
// The screens' fit tests (m17_*_fit_test, each now with
// expectStripTextNotClipped) show the clipping is gone; this pins the other
// half — that nothing changed at 1x — for the six strips that use it, with the
// numbers they pass (base height, chip text style, chip padding + border).

typedef _Strip = (String, double, TextStyle, double);

const _strips = <_Strip>[
  ('AI coach quick prompts', 40, TextStyle(fontSize: 12), 18),
  ('Habits categories', 34, TextStyle(fontSize: 12), 14),
  (
    'Copilot clients',
    40,
    TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
    18
  ),
  (
    'Marketplace specialties',
    36,
    TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    14
  ),
  ('Workouts tabs', 40, TextStyle(fontSize: 13), 2),
  ('Exercise library tabs', 36, TextStyle(fontSize: 11, letterSpacing: 1), 2),
];

void main() {
  Future<double> stripHeight(WidgetTester t, _Strip s, double scale) async {
    final (_, base, style, padding) = s;
    fitWindow(t, 390, 844, scale);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChipStrip(
          base: base,
          style: style,
          padding: padding,
          child: ListView(scrollDirection: Axis.horizontal, children: [
            Container(
              padding: EdgeInsets.symmetric(
                  horizontal: 14, vertical: (padding - 2) / 2),
              decoration: BoxDecoration(border: Border.all()),
              child: Text('Plan my week', style: style),
            ),
          ]),
        ),
      ),
    ));
    expectStripTextNotClipped(t, find.byType(Scaffold));
    return t.getSize(find.byType(ChipStrip)).height;
  }

  for (final s in _strips) {
    final (name, base, _, _) = s;
    testWidgets('$name: at 1x the strip is $base tall, as before', (t) async {
      expect(await stripHeight(t, s, 1.0), base);
    });
    testWidgets('$name: at 1.3x–3x it grows only as its text needs', (t) async {
      var last = base;
      for (final scale in [1.3, 2.0, 3.0]) {
        final h = await stripHeight(t, s, scale);
        expect(h, greaterThanOrEqualTo(last), reason: '$scale');
        last = h;
      }
      expect(last, greaterThan(base), reason: 'at 3x the text needs more');
    });
  }

  testWidgets('measured where the chips are drawn: under the Scaffold',
      (t) async {
    // The screen's own build context sits above its Scaffold, where the
    // default text style has no Material line height; ChipStrip measures from
    // its own place, so at 3x it is a Material body line + padding — taller
    // than the bare font size (12 x 3) the first version measured.
    fitWindow(t, 390, 844, 3.0);
    late TextStyle body;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(builder: (context) {
          body = Theme.of(context).textTheme.bodyMedium!;
          return const ChipStrip(
              base: 40,
              style: TextStyle(fontSize: 12),
              padding: 18,
              child: SizedBox());
        }),
      ),
    ));
    final line = TextPainter(
      text: TextSpan(text: 'Hg', style: body.copyWith(fontSize: 12)),
      textScaler: const TextScaler.linear(3),
      textDirection: TextDirection.ltr,
    )..layout();
    addTearDown(line.dispose);
    expect(line.height, greaterThan(12 * 3 + 1),
        reason: 'premise: Material\'s body style has a line height');
    expect(t.getSize(find.byType(ChipStrip)).height,
        closeTo(line.height + 18, 0.01));
  });

  // Mission 17 · UX-50 · the badges: TextFitSquare / textFitSide keep each
  // badge's size at 1x and grow it only as its text needs.
  const badges = <(String, double, double, String, TextStyle)>[
    (
      'Workout Zone exercise number',
      32,
      8,
      '1',
      TextStyle(fontWeight: FontWeight.w800, fontSize: 13)
    ),
    (
      'exercise step number',
      24,
      6,
      '1',
      TextStyle(fontSize: 11, fontWeight: FontWeight.w700)
    ),
    (
      'meal letter',
      40,
      8,
      'C',
      TextStyle(fontSize: 16, fontWeight: FontWeight.w800)
    ),
    (
      'coach initial',
      52,
      10,
      'A',
      TextStyle(fontSize: 22, fontWeight: FontWeight.w800)
    ),
    ('habit emoji ring', 52, 16, '💧', TextStyle(fontSize: 20)),
  ];
  for (final (name, base, padding, text, style) in badges) {
    testWidgets('$name: $base at 1x, as before; larger only as its text needs',
        (t) async {
      var last = 0.0;
      for (final scale in [1.0, 1.3, 2.0, 3.0]) {
        fitWindow(t, 390, 844, scale);
        await t.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Center(
              child: TextFitSquare(
                  base: base, padding: padding, text: text, style: style),
            ),
          ),
        ));
        final side = t.getSize(find.byType(TextFitSquare));
        expect(side.width, side.height, reason: 'square');
        if (scale == 1.0) expect(side.width, base, reason: 'as before');
        expect(side.width, greaterThanOrEqualTo(last));
        last = side.width;
        expectTextNotClipped(t, find.text(text));
        expectWholeOnOneLine(t, find.text(text));
      }
      expect(last, greaterThan(base), reason: 'at 3x the text needs more');
    });
  }
}
