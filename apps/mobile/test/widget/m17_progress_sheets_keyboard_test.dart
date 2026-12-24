import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · CN-1 · the keyboard covered the Log Measurements and Log Weight
// sheets on /progress.
//
// Both are opened scroll-controlled, and a scroll-controlled sheet is not
// moved above the keyboard for it: the sheet has to pad itself by the
// keyboard's height (`viewInsets.bottom`), as every other sheet with a text
// field in the app does. These two padded only the safe area, so with the
// keypad up the lower measurements and the Save button sat under it — and the
// weight sheet, with no scroll view, could not be scrolled to Save at all.
//
// The keyboard is simulated with the view's insets, as the platform reports
// it. Harness: the real sheets, an injected row writer (as
// m15_progress_log_sheets_input_test.dart). MOCKED.
//
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission17/before_copies/cn1/ (failfirst/m17_cn1_prefix.log).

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

/// A phone with the keypad up: [keyboard] px of its height are covered.
void _phone(WidgetTester t, Size size, double keyboard) {
  t.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0
    ..viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(t.view.reset);
  // No overflow is tolerated: the weight sheet's (QAX-UI-01/02), once
  // filtered here, are fixed (m17_weight_sheet_fit_test.dart). Review of
  // CN-1, progress/nutrition reviewer F5.
}

/// The top of the keypad, in logical px.
double _keyboardTop(WidgetTester t) =>
    t.view.physicalSize.height - t.view.viewInsets.bottom;

Future<void> _open(WidgetTester t) async {
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
}

/// [what] can be brought into view, and then lies wholly above the keypad.
Future<void> _expectAboveKeyboard(
    WidgetTester t, Finder what, String name) async {
  await t.ensureVisible(what);
  await t.pumpAndSettle();
  expect(t.getRect(what).bottom, lessThanOrEqualTo(_keyboardTop(t)),
      reason: 'THE defect: $name was under the keyboard');
}

void main() {
  for (final (label, size, keyboard) in [
    ('390×844, keypad 300', const Size(390, 844), 300.0),
    ('320×568, keypad 260', const Size(320, 568), 260.0),
  ]) {
    group(label, () {
      testWidgets(
          'Log Measurements: the last field and Save are above the '
          'keypad, and Save still saves', (t) async {
        _phone(t, size, keyboard);
        final rows = <Map<String, dynamic>>[];
        await t.pumpWidget(_launcher(() => LogMeasurementSheet(
              onSaved: () {},
              writeRow: (table, row) async => rows.add(row),
            )));
        await _open(t);
        final thighs = find.byType(TextField).last;
        await t.ensureVisible(thighs);
        await t.enterText(thighs, '55');
        await _expectAboveKeyboard(t, thighs, 'the Thighs field');
        await _expectAboveKeyboard(
            t, find.text('Save Measurements'), 'Save Measurements');
        await t.tap(find.text('Save Measurements'));
        await t.pumpAndSettle();
        // Final review R4-F7: nothing thrown (was taken and ignored).
        expect(t.takeException(), isNull);
        expect(rows.single['thighs_cm'], 55);
      });

      testWidgets(
          'Log Weight: with the note open, the note and Save are above '
          'the keypad, and Save still saves', (t) async {
        _phone(t, size, keyboard);
        final rows = <Map<String, dynamic>>[];
        await t.pumpWidget(_launcher(() => LogWeightSheet(
              initialKg: 80,
              onSaved: () {},
              writeRow: (table, row) async => rows.add(row),
            )));
        await _open(t);
        await t.ensureVisible(find.text('Add Note'));
        await t.tap(find.text('Add Note'));
        await t.pumpAndSettle();
        final note = find.byType(TextField);
        await t.enterText(note, 'Felt strong');
        await _expectAboveKeyboard(t, note, 'the note');
        await _expectAboveKeyboard(t, find.text('Save Entry'), 'Save Entry');
        await t.tap(find.text('Save Entry'));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(rows, hasLength(1));
      });
    });
  }

  testWidgets(
      'control: with no keyboard the sheets sit at the bottom edge, '
      'as before', (t) async {
    _phone(t, const Size(390, 844), 0);
    await t.pumpWidget(_launcher(() => LogMeasurementSheet(onSaved: () {})));
    await _open(t);
    final sheet = t.getRect(find.byType(LogMeasurementSheet));
    expect(sheet.bottom, 844);
  });
}
