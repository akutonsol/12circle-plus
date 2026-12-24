// Mission 15 · workout engine (round 2, finding 5): a saved load is SHOWN to
// one decimal, and that rounded text was what got logged.
//
// The row fills its weight field from the saved draft through `_fmt` (one
// decimal), and Log set then parsed the field. A 41.25 kg draft was logged as
// 41.3 kg; a 60 kg prescription drafted in lb showed "132.3" and was logged as
// 60.0103 kg — wrong values carried into records, volume and history. The
// display stays as it is; a field the member did not change logs the value it
// was filled from.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/set_tracker_row.dart';

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: Material(child: child)));

void main() {
  late double? weightKg;
  late List<double> drafts;

  SetTrackerRow row({String unit = 'kg', double? saved, int? savedReps}) =>
      SetTrackerRow(
        setNumber: 1,
        targetReps: 10,
        targetWeight: 60,
        completed: false,
        unit: unit,
        savedWeightKg: saved,
        savedReps: savedReps,
        onCompleted: (r, w, e, _) => weightKg = w,
        onChanged: (r, w, e, _) => drafts.add(w),
      );

  setUp(() {
    weightKg = null;
    drafts = [];
  });

  Finder field(int i) => find.byType(TextField).at(i);
  String textOf(WidgetTester t, int i) =>
      t.widget<TextField>(field(i)).controller!.text;

  Future<void> logSet(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.check));
    await t.pump();
  }

  testWidgets('a 41.25 kg draft, untouched, is logged as 41.25', (t) async {
    await t.pumpWidget(_host(row(saved: 41.25, savedReps: 8)));
    await t.pump();
    expect(textOf(t, 0), '41.3', reason: 'premise: shown to one decimal');
    await logSet(t);
    expect(weightKg, 41.25, reason: 'THE defect: the rounded text was logged');
  });

  testWidgets('a 60 kg draft shown in lb, untouched, is logged as 60 kg', (t) async {
    await t.pumpWidget(_host(row(unit: 'lb', saved: 60, savedReps: 8)));
    await t.pump();
    expect(textOf(t, 0), '132.3', reason: 'premise');
    await logSet(t);
    expect(weightKg, 60, reason: 'THE defect: 132.3 lb = 60.0103 kg was logged');
  });

  testWidgets('a draft that arrives after the first frame (restore) is kept exact',
      (t) async {
    late StateSetter set;
    double? saved;
    await t.pumpWidget(_host(StatefulBuilder(builder: (_, s) {
      set = s;
      return row(saved: saved, savedReps: 8);
    })));
    await t.pump();
    set(() => saved = 41.25);
    await t.pump();
    await t.pump();
    expect(textOf(t, 0), '41.3', reason: 'premise: filled after the frame');
    await logSet(t);
    expect(weightKg, 41.25);
  });

  testWidgets('control: a weight the member changes is logged as typed', (t) async {
    await t.pumpWidget(_host(row(saved: 41.25, savedReps: 8)));
    await t.pump();
    await t.enterText(field(0), '41.5');
    await logSet(t);
    expect(weightKg, 41.5);
  });

  testWidgets('the draft of an untouched row keeps the exact value', (t) async {
    await t.pumpWidget(_host(row(saved: 41.25, savedReps: 8)));
    await t.pump();
    await t.enterText(field(1), '9');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(drafts, isNotEmpty, reason: 'premise: a draft was saved');
    expect(drafts.last, 41.25);
  });

  testWidgets('typed by the member, the shown text is theirs: "41.3" is 41.3',
      (t) async {
    await t.pumpWidget(_host(row(saved: 41.25, savedReps: 8)));
    await t.pump();
    await t.enterText(field(0), '41.');
    await t.enterText(field(0), '41.3');
    await logSet(t);
    expect(weightKg, 41.3);
  });

  testWidgets('after a switch of unit the old text is not the saved value',
      (t) async {
    late StateSetter set;
    var unit = 'kg';
    await t.pumpWidget(_host(StatefulBuilder(builder: (_, s) {
      set = s;
      return row(unit: unit, saved: 41.25, savedReps: 8);
    })));
    await t.pump();
    set(() => unit = 'lb');
    await t.pump();
    expect(textOf(t, 0), '41.3', reason: 'premise: not re-filled');
    await logSet(t);
    expect(weightKg, closeTo(41.3 * 0.45359237, 1e-9),
        reason: 'read as typed, in the unit shown');
  });

  testWidgets('control: cleared, the field logs the prescription', (t) async {
    await t.pumpWidget(_host(row(saved: 41.25, savedReps: 8)));
    await t.pump();
    await t.enterText(field(0), '');
    await logSet(t);
    expect(weightKg, 60);
  });
}
