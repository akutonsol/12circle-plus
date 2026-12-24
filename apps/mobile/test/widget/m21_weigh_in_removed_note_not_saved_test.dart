import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 21 · E-03 · "Remove Note" on Log Weight only hid the field.
//
// The member types a note, taps "Remove Note", and saves. The note field is
// gone from the sheet, but Save still read the controller, so the note was
// stored on the weigh-in, where the member's coach can read it. A note the
// member removed is not saved.
//
// MOCKED: the sheet's write (`writeRow`), as m19_log_weight_range_drawn.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission21/before_copies/fix1_E03/.

void main() {
  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
  }

  Future<List<Map<String, dynamic>>> openSheet(WidgetTester t) async {
    phone(t);
    final rows = <Map<String, dynamic>>[];
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: LogWeightSheet(
            initialKg: 80,
            onSaved: () {},
            writeRow: (table, row) async => rows.add(row),
          ),
        ),
      ),
    ));
    return rows;
  }

  Future<void> typeNote(WidgetTester t, String note) async {
    await t.tap(find.text('Add Note'));
    await t.pump();
    await t.enterText(find.byType(TextField), note);
    await t.pump();
  }

  testWidgets('a note the member removed before saving is not stored',
      (t) async {
    final rows = await openSheet(t);
    await typeNote(t, 'private: knee hurts');

    await t.tap(find.text('Remove Note'));
    await t.pump();
    expect(find.byType(TextField), findsNothing,
        reason: 'premise: the note field is gone from the sheet');

    await t.tap(find.text('Save Entry'));
    await t.pumpAndSettle();

    expect(rows, hasLength(1));
    expect(rows.single['note'], isNull,
        reason: 'THE defect: the removed note was saved with the weigh-in');
  });

  testWidgets('control: a note still shown when saving is stored', (t) async {
    final rows = await openSheet(t);
    await typeNote(t, 'felt strong');

    await t.tap(find.text('Save Entry'));
    await t.pumpAndSettle();

    expect(rows.single['note'], 'felt strong');
  });

  testWidgets('control: removing and adding the note again keeps the text',
      (t) async {
    final rows = await openSheet(t);
    await typeNote(t, 'second thoughts');
    await t.tap(find.text('Remove Note'));
    await t.pump();
    await t.tap(find.text('Add Note'));
    await t.pump();

    await t.tap(find.text('Save Entry'));
    await t.pumpAndSettle();

    expect(rows.single['note'], 'second thoughts');
  });
}
