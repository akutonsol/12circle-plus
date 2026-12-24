// M15 · what the Log Measurements and Log Weight sheets on /progress save.
//
// Before the fix:
//  * the measurement sheet read each field with `double.tryParse`, so "85,5"
//    (a comma-decimal keyboard) and "abc" were silently dropped, and the row
//    was still inserted with only `logged_at`. That empty row then became the
//    "latest" measurement and blanked Body Progress. 0 and negatives were
//    stored as measurements;
//  * the weight sheet saved whatever weight it held, including one outside its
//    own ruler's 30-250 kg: the 0.0 kg it opens at for a member with no weight
//    yet (until the ruler moves it up to 30), or a current weight above 250.
//
// Harness: the real sheets with an injected row writer, as in
// progress_log_sheets_failure_test.dart.
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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

/// A phone viewport. The weight sheet's QAX-UI-01/02 overflows, once
/// filtered here, are fixed in Mission 17: no overflow is tolerated.
void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<void> _open(WidgetTester tester) async {
  _phone(tester);
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _tapSave(WidgetTester tester, String label) async {
  await tester.ensureVisible(find.text(label));
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

/// The measurement field for [label] ("Chest", "Waist", ...): the sheet's
/// fields are in that order.
Finder _field(String label) {
  const order = ['Chest', 'Waist', 'Hips', 'Arms', 'Thighs'];
  return find.byType(TextField).at(order.indexOf(label));
}

void main() {
  group('Log Measurements', () {
    testWidgets('"85,5" in Waist is saved as 85.5 cm, not dropped', (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            onSaved: () {},
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await tester.enterText(_field('Waist'), '85,5');
      await _tapSave(tester, 'Save Measurements');
      tester.takeException(); // the points award has no Supabase here

      expect(rows, hasLength(1));
      expect(rows.single['waist_cm'], 85.5,
          reason: 'THE defect: a comma decimal was dropped and an empty row saved');
      expect(rows.single.keys.toSet(), {'logged_at', 'waist_cm'});
    });

    testWidgets('"abc" in Waist: nothing is written and the field is named',
        (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await tester.enterText(_field('Chest'), '100');
      await tester.enterText(_field('Waist'), 'abc');
      await _tapSave(tester, 'Save Measurements');

      expect(tester.takeException(), isNull);
      expect(rows, isEmpty,
          reason: 'THE defect: the row was saved without the waist typed');
      expect(find.textContaining('Check the waist: "abc"'), findsOneWidget);
      expect(find.text('Save Measurements'), findsOneWidget,
          reason: 'the sheet stays open over what was typed');
      expect(find.widgetWithText(TextField, 'abc'), findsOneWidget,
          reason: 'nothing typed is rewritten');
    });

    for (final typed in ['0', '0.0']) {
      testWidgets('"$typed" in Hips is not a measurement: nothing is written',
          (tester) async {
        final rows = <Map<String, dynamic>>[];
        await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
              writeRow: (t, row) async => rows.add(row),
            )));
        await _open(tester);
        await tester.enterText(_field('Hips'), typed);
        await _tapSave(tester, 'Save Measurements');

        expect(rows, isEmpty);
        expect(find.textContaining('Check the hips: "$typed"'), findsOneWidget);
      });
    }

    testWidgets('"-80" in Arms is refused, never read as 80', (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await tester.enterText(_field('Arms'), '-80');
      await _tapSave(tester, 'Save Measurements');

      expect(rows, isEmpty);
      expect(find.textContaining('Check the arms: "-80"'), findsOneWidget);
    });

    // Independent review 2 (mission 15): with every field blank the sheet
    // still inserted a row holding only logged_at, which became the "latest"
    // measurement and blanked Body Progress, and awarded check-in points.
    testWidgets('every field blank: nothing is written and the sheet says so',
        (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await _tapSave(tester, 'Save Measurements');

      expect(rows, isEmpty, reason: 'THE defect: an empty row was stored');
      expect(find.text('Enter at least one measurement.'), findsOneWidget);
      expect(find.text('Save Measurements'), findsOneWidget,
          reason: 'the sheet stays open');
    });

    testWidgets('POSITIVE CONTROL: prefilled values are saved as they were',
        (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            initial: const {'chest_cm': 101.5, 'waist_cm': 84, 'hips_cm': null},
            onSaved: () {},
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await _tapSave(tester, 'Save Measurements');
      tester.takeException(); // the points award has no Supabase here

      expect(rows.single['chest_cm'], 101.5);
      expect(rows.single['waist_cm'], 84.0);
      expect(rows.single.containsKey('hips_cm'), isFalse);
    });
  });

  group('Log Weight', () {
    // The sheet opens at the member's current weight: 0 for a member with no
    // weight yet. The ruler moves a value below its 30 kg minimum up to 30 a
    // frame or two after it is first laid out, so 0 kg is only on the sheet
    // until then: Save is tapped on the first frame here, before the ruler
    // has moved. A weight above the ruler's 250 kg maximum is never moved.
    for (final kg in [0.0, 12.0]) {
      testWidgets('$kg kg, below the ruler\'s 30 kg minimum: Save writes '
          'nothing and says so', (tester) async {
        _phone(tester);
        var writes = 0;
        var saved = 0;
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: LogWeightSheet(
                initialKg: kg,
                onSaved: () => saved++,
                writeRow: (t, row) async => writes++,
              ),
            ),
          ),
        ));
        expect(find.text(kg.toStringAsFixed(1)), findsOneWidget,
            reason: 'premise: the sheet shows $kg kg when Save is tapped');
        await tester.tap(find.text('Save Entry'));
        await tester.pump();

        expect(writes, 0, reason: 'THE defect: $kg kg was stored as a weigh-in');
        expect(saved, 0);
        expect(find.textContaining('between 30 and 250 kg'), findsOneWidget);
        expect(find.text('Save Entry'), findsOneWidget);
        await tester.pumpAndSettle();
      });
    }

    testWidgets('300 kg, above the ruler\'s 250 kg maximum: Save writes nothing '
        'and says so', (tester) async {
      var writes = 0;
      await tester.pumpWidget(_launcher(() => LogWeightSheet(
            initialKg: 300,
            onSaved: () {},
            writeRow: (t, row) async => writes++,
          )));
      await _open(tester);
      expect(find.text('300.0'), findsOneWidget, reason: 'premise');
      await _tapSave(tester, 'Save Entry');

      expect(writes, 0, reason: 'THE defect: 300 kg was stored as a weigh-in');
      expect(find.textContaining('between 30 and 250 kg'), findsOneWidget);
      expect(find.text('Save Entry'), findsOneWidget);
    });

    for (final kg in [30.0, 250.0]) {
      testWidgets('POSITIVE CONTROL: the ruler\'s own end, $kg kg, is saved',
          (tester) async {
        final rows = <Map<String, dynamic>>[];
        await tester.pumpWidget(_launcher(() => LogWeightSheet(
              initialKg: kg,
              onSaved: () {},
              writeRow: (t, row) async => rows.add(row),
            )));
        await _open(tester);
        await _tapSave(tester, 'Save Entry');

        expect(rows.single['weight_kg'], kg);
        expect(find.text('Save Entry'), findsNothing);
      });
    }
  });

  // Mission 15 (lead review of this lane): the ruler always holds kilograms;
  // LBS only changes the number drawn (`_weight * 2.20462`). Save divided the
  // kilograms by 2.20462 again when LBS was selected, so 80 kg shown as
  // 176.4 lbs was stored as 36.3 kg. Present at cb3b883.
  group('Log Weight in LBS', () {
    testWidgets('80 kg shown as 176.4 lbs is stored as 80 kg', (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogWeightSheet(
            initialKg: 80,
            onSaved: () {},
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await tester.tap(find.text('LBS'));
      await tester.pumpAndSettle();
      expect(find.text('176.4'), findsOneWidget,
          reason: 'guard the premise: the sheet shows the weight in pounds');
      await _tapSave(tester, 'Save Entry');

      expect(rows.single['weight_kg'] as double, closeTo(80, 1e-9),
          reason: 'what is shown in pounds is what is stored in kilograms');
    });

    testWidgets('control: the same weight in KG is stored as 80 kg', (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogWeightSheet(
            initialKg: 80,
            onSaved: () {},
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      expect(find.text('80.0'), findsOneWidget);
      await _tapSave(tester, 'Save Entry');

      expect(rows.single['weight_kg'] as double, closeTo(80, 1e-9));
    });
  });
}
