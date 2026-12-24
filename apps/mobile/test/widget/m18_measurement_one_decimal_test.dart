// Mission 18 · CL-5 (completeness sweep): Log Measurements accepted two
// decimals, and the column keeps one.
//
// `body_measurements.*_cm` is numeric(5,1) (supabase/migrations/000) and the
// sheet's prefill is already `toStringAsFixed(1)`. The sheet read each field
// with `parseDecimalInput`'s default of 2 decimals, so "82.25" was accepted
// and Postgres stored (and the app then showed) 82.3: a value typed was
// rewritten, which the sheet's own doc ("Nothing typed is rewritten") and
// decimal_input.dart ("Too many digits are refused, never truncated") rule
// out. And "9999.95" passed, overflowed numeric(5,1), and was told as a
// connection failure. One decimal is now the limit, refused with the helper's
// existing "too many decimals" words.
//
// Harness: the real sheet with an injected row writer, as in
// m15_progress_log_sheets_input_test.dart.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission18/before_copies/cl5/ (failfirst/m18_cl5_prefix.log).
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

Future<void> _open(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _save(WidgetTester tester) async {
  await tester.ensureVisible(find.text('Save Measurements'));
  await tester.tap(find.text('Save Measurements'));
  await tester.pumpAndSettle();
}

Finder _field(String label) {
  const order = ['Chest', 'Waist', 'Hips', 'Arms', 'Thighs'];
  return find.byType(TextField).at(order.indexOf(label));
}

void main() {
  for (final typed in ['82.25', '82,25', '9999.95']) {
    testWidgets('"$typed" in Waist is refused, not stored rounded',
        (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await tester.enterText(_field('Waist'), typed);
      await _save(tester);

      expect(tester.takeException(), isNull);
      expect(rows, isEmpty,
          reason: 'THE defect: "$typed" was sent and the one-decimal column '
              'rounded it (or overflowed)');
      expect(
          find.text('Check the waist: "$typed" has too many decimals: use at '
              'most 1 decimal.'),
          findsOneWidget);
      expect(find.widgetWithText(TextField, typed), findsOneWidget,
          reason: 'nothing typed is rewritten');
    });
  }

  for (final (typed, stored) in [
    ('82.5', 82.5),
    ('82,5', 82.5),
    ('9999.9', 9999.9),
    ('82', 82.0)
  ]) {
    testWidgets('control: "$typed" (what the column keeps) is saved as $stored',
        (tester) async {
      final rows = <Map<String, dynamic>>[];
      await tester.pumpWidget(_launcher(() => LogMeasurementSheet(
            onSaved: () {},
            writeRow: (t, row) async => rows.add(row),
          )));
      await _open(tester);
      await tester.enterText(_field('Waist'), typed);
      await _save(tester);
      tester.takeException(); // the points award has no Supabase here

      expect(rows, hasLength(1));
      expect(rows.single['waist_cm'], stored);
    });
  }
}
