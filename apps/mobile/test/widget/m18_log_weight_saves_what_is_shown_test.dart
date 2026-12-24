import 'dart:ui' show Tristate;

import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

// M18 · NP-7 (sweep NUTRITION_PROGRESS_DEEP). The Log Weight sheet draws its
// weight to one decimal (in kg, or in lbs = kg × 2.20462) but saved the ruler's
// unrounded kilograms: a ruler resting between ticks (a drag, or a stored
// 80.09 it opened on) showed "80.1" and stored 80.09 (weight_kg is
// numeric(5,2)). Two weigh-ins both shown as "55.0" then read "+0.1 kg". The
// figure shown is now what is stored (CL-5: what the member sees is what is
// stored); in LBS, the lbs figure shown, converted to kg at the column's two
// decimals.
//
// HOW TO SEE IT FAIL: restore lib/features/progress/presentation/
// progress_screen.dart from cplus-run/mission18/before_copies/np7/.

Widget _launcher(Widget Function() sheet) => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showModalBottomSheet(
              context: ctx,
              isScrollControlled: true,
              builder: (_) => sheet(),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

Future<List<Map<String, dynamic>>> _saveFrom(WidgetTester t, double kg,
    {bool lbs = false, required String shown}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  final rows = <Map<String, dynamic>>[];
  await t.pumpWidget(_launcher(() => LogWeightSheet(
        initialKg: kg,
        onSaved: () {},
        writeRow: (table, row) async => rows.add(row),
      )));
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
  if (lbs) {
    await t.tap(find.text('LBS'));
    await t.pumpAndSettle();
  }
  expect(find.text(shown), findsOneWidget, reason: 'premise: the sheet shows');
  await t.ensureVisible(find.text('Save Entry'));
  await t.tap(find.text('Save Entry'));
  await t.pumpAndSettle();
  expect(rows, hasLength(1), reason: 'premise: saved');
  return rows;
}

void main() {
  testWidgets('shown "80.1 kg" is stored as 80.1, not 80.09', (t) async {
    final rows = await _saveFrom(t, 80.09, shown: '80.1');
    expect(rows.single['weight_kg'], 80.1,
        reason: 'THE defect: stored 80.09 while "80.1" was shown');
  });

  testWidgets('a half drawn rounded down is stored as drawn (review F2)',
      (t) async {
    // `toStringAsFixed(1)` draws 80.05 as "80.0"; `round()` made it 80.1.
    final rows = await _saveFrom(t, 80.05, shown: '80.0');
    expect(rows.single['weight_kg'], 80.0,
        reason: 'THE defect: "80.0" shown, 80.1 stored');
    // 70.35 is what LBS stores for 155.1 lbs; reopened in KG it draws "70.3".
    final again = await _saveFrom(t, 70.35, shown: '70.3');
    expect(again.single['weight_kg'], 70.3,
        reason: 'THE defect: "70.3" shown, 70.4 stored');
  });

  testWidgets('shown "54.96" as "55.0": stored 55.0', (t) async {
    final rows = await _saveFrom(t, 54.96, shown: '55.0');
    expect(rows.single['weight_kg'], 55.0, reason: 'THE defect: stored 54.96');
  });

  testWidgets('in LBS, the lbs figure shown is what is stored', (t) async {
    // 80.09 kg is drawn as 176.6 lbs; 176.6 lbs is 80.10 kg.
    final rows = await _saveFrom(t, 80.09, lbs: true, shown: '176.6');
    final kg = rows.single['weight_kg'] as double;
    expect((kg * 2.20462).toStringAsFixed(1), '176.6',
        reason: 'reads back as the figure that was shown');
    expect(kg, 80.1, reason: 'THE defect: stored 80.09');
  });

  testWidgets(
      'in LBS, a figure no one-decimal kg draws is stored as that figure',
      (t) async {
    // 80.07 kg is drawn as 176.5 lbs, which no one-decimal kg draws
    // (80.0 is 176.4, 80.1 is 176.6): 176.5 lbs is 80.06 kg, not 80.1.
    final rows = await _saveFrom(t, 80.07, lbs: true, shown: '176.5');
    final kg = rows.single['weight_kg'] as double;
    expect((kg * 2.20462).toStringAsFixed(1), '176.5',
        reason: 'reads back as the figure that was shown');
    expect(kg, 80.06);
  });

  testWidgets('control: in LBS, a whole-tick kg is stored unchanged',
      (t) async {
    // 80 kg is drawn as 176.4 lbs; converting 176.4 back would be 80.01.
    final rows = await _saveFrom(t, 80.0, lbs: true, shown: '176.4');
    expect(rows.single['weight_kg'], 80.0);
  });

  testWidgets('NP-11: LBS and KG are buttons and say which is in use',
      (t) async {
    final h = t.ensureSemantics();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(_launcher(() => LogWeightSheet(
          initialKg: 80,
          onSaved: () {},
          writeRow: (table, row) async {},
        )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    SemanticsData unit(String u) =>
        t.getSemantics(find.text(u)).getSemanticsData();
    expect(unit('KG').flagsCollection.isButton, isTrue,
        reason: 'THE defect: read as plain text');
    expect(unit('KG').flagsCollection.isSelected, Tristate.isTrue,
        reason: 'THE defect: the unit in use was shown by colour only');
    expect(unit('LBS').flagsCollection.isSelected, isNot(Tristate.none));
    expect(unit('LBS').flagsCollection.isSelected, Tristate.isFalse);
    h.dispose();
  });

  testWidgets('control: a whole-tick weight is stored unchanged', (t) async {
    final rows = await _saveFrom(t, 80.0, shown: '80.0');
    expect(rows.single['weight_kg'], 80.0);
  });
}
