import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 19 · M18 RS-N4 (recorded gap) · Log Weight's range check used the
// unrounded weight.
//
// M18 NP-7 made Save store the figure DRAWN (one decimal). The range check
// before it still read the unrounded weight: 250.04 kg drawn "250.0" was
// refused "between 30 and 250 kg", and 29.96 drawn "30.0" (Save on the first
// frame, before the ruler moves it) the same. The check now reads the drawn
// figure, which is what is stored.
//
// MOCKED: the sheet's write (`writeRow`), as m15_progress_log_sheets_input.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission19/before_copies/batch5/.

void main() {
  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
  }

  for (final (kg, drawn) in [(250.04, 250.0), (29.96, 30.0)]) {
    testWidgets(
        '$kg kg is drawn "${drawn.toStringAsFixed(1)}" and saved as '
        '$drawn, not refused', (t) async {
      phone(t);
      final rows = <Map<String, dynamic>>[];
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: LogWeightSheet(
              initialKg: kg,
              onSaved: () {},
              writeRow: (table, row) async => rows.add(row),
            ),
          ),
        ),
      ));
      expect(find.text(drawn.toStringAsFixed(1)), findsOneWidget,
          reason: 'premise: what the member sees');
      // On the first frame, before the ruler moves a value below its end.
      await t.tap(find.text('Save Entry'));
      await t.pump();
      expect(find.textContaining('between 30 and 250 kg'), findsNothing,
          reason: 'THE defect: a weight drawn inside the range was refused');
      await t.pumpAndSettle();
      expect(rows.single['weight_kg'], drawn);
    });
  }

  testWidgets('control: 250.06 kg, drawn "250.1", is still refused', (t) async {
    phone(t);
    var writes = 0;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: LogWeightSheet(
            initialKg: 250.06,
            onSaved: () {},
            writeRow: (table, row) async => writes++,
          ),
        ),
      ),
    ));
    expect(find.text('250.1'), findsOneWidget, reason: 'premise');
    await t.tap(find.text('Save Entry'));
    await t.pump();
    expect(find.textContaining('between 30 and 250 kg'), findsOneWidget);
    expect(writes, 0);
    await t.pumpAndSettle();
  });
}
