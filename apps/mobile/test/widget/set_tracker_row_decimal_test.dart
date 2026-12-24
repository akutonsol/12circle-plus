// J7 · a set's load and RPE take a decimal, with a point or a comma
// (P5 app-journey audit, P2).
//
// The weight and RPE fields used `TextInputType.number` (no decimal key on
// iOS), and `double.tryParse` read a comma decimal as nothing -- the row then
// logged the PRESCRIBED weight while the member's "62,5" stood in the field.
//
// Source review (2026-12-06): the formatters that replaced it rewrote input --
// typing "1,200" left "1,20" in the field and logged 1.2 kg; "1.2" reps became
// 12; "-62" and "6a2" became 62. Now the field keeps exactly what was typed or
// pasted; what cannot be read is outlined, is not saved as a draft, and the set
// is not logged until it is fixed.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/set_tracker_row.dart';

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: Material(child: child)));

void main() {
  late int? reps;
  late double? weightKg;
  late double? rpe;
  late int logged;
  late List<(int, double)> drafts;

  Future<void> pumpRow(WidgetTester t, {String unit = 'kg'}) async {
    reps = null;
    weightKg = null;
    rpe = null;
    logged = 0;
    drafts = [];
    await t.pumpWidget(_host(SetTrackerRow(
      setNumber: 1,
      targetReps: 10,
      targetWeight: 60,
      completed: false,
      unit: unit,
      showRpe: true,
      onCompleted: (r, w, e, _) {
        logged++;
        reps = r;
        weightKg = w;
        rpe = e;
      },
      onChanged: (r, w, e, _) => drafts.add((r, w)),
    )));
    await t.pump();
  }

  Finder field(int i) => find.byType(TextField).at(i);
  String textOf(WidgetTester t, int i) => t.widget<TextField>(field(i)).controller!.text;

  /// Types [s] one character at a time, as a keyboard does (each keystroke is
  /// an edit the field's formatters see).
  Future<void> typeInto(WidgetTester t, int i, String s) async {
    for (var n = 1; n <= s.length; n++) {
      await t.enterText(field(i), s.substring(0, n));
    }
    await t.pump();
  }

  Future<void> logSet(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.check));
    await t.pump();
  }

  testWidgets('a comma decimal weight is logged as typed, not as the prescription', (t) async {
    await pumpRow(t);
    await t.enterText(field(0), '62,5');
    await t.enterText(field(1), '8');
    await logSet(t);
    expect(weightKg, 62.5, reason: 'THE defect: 60 (the prescription) was logged');
    expect(reps, 8);
  });

  testWidgets('a point decimal weight and a decimal RPE are logged as typed', (t) async {
    await pumpRow(t);
    await typeInto(t, 0, '62.5');
    await typeInto(t, 2, '7,5');
    await logSet(t);
    expect(weightKg, 62.5);
    expect(rpe, 7.5);
  });

  testWidgets('pounds with a comma are converted from what was typed', (t) async {
    await pumpRow(t, unit: 'lb');
    await t.enterText(field(0), '135,5');
    await logSet(t);
    expect(weightKg, closeTo(135.5 * 0.45359237, 0.01));
  });

  testWidgets('control: an empty weight still logs the prescription', (t) async {
    await pumpRow(t);
    await logSet(t);
    expect(weightKg, 60);
    expect(reps, 10);
  });

  testWidgets('load and RPE offer a decimal keyboard; reps a whole-number one', (t) async {
    await pumpRow(t);
    TextField tf(int i) => t.widget<TextField>(field(i));
    expect(tf(0).keyboardType, const TextInputType.numberWithOptions(decimal: true));
    expect(tf(2).keyboardType, const TextInputType.numberWithOptions(decimal: true));
    expect(tf(1).keyboardType, TextInputType.number);
  });

  // ── Source review: input is never rewritten into a different number ──────
  group('what cannot be read is kept as entered, flagged, and not logged', () {
    final cases = <({String name, int field, String text})>[
      (name: '"1,200" weight', field: 0, text: '1,200'),
      (name: '"-62" weight', field: 0, text: '-62'),
      (name: '"6a2" weight', field: 0, text: '6a2'),
      (name: '"62.5.1" weight', field: 0, text: '62.5.1'),
      (name: '"1.2" reps', field: 1, text: '1.2'),
      (name: '"-8" reps', field: 1, text: '-8'),
      (name: '"1234" reps', field: 1, text: '1234'),
      (name: '"7.55" RPE', field: 2, text: '7.55'),
    ];
    for (final c in cases) {
      for (final pasted in [false, true]) {
        testWidgets('${c.name}, ${pasted ? 'pasted' : 'typed'}', (t) async {
          await pumpRow(t);
          if (pasted) {
            await t.enterText(field(c.field), c.text);
            await t.pump();
          } else {
            await typeInto(t, c.field, c.text);
          }
          expect(textOf(t, c.field), c.text,
              reason: 'THE defect: the field was rewritten into another number');
          await logSet(t);
          expect(logged, 0, reason: 'a value that cannot be read must not be logged');
          expect(find.byType(SnackBar), findsOneWidget, reason: 'and the member is told why');
          expect(find.textContaining(c.text), findsWidgets);
        });
      }
    }

    testWidgets('a field that cannot be read is not saved as a draft (it would '
        'save the prescription)', (t) async {
      await pumpRow(t);
      await typeInto(t, 0, '1,200');
      await t.pump(const Duration(seconds: 2));
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump(const Duration(seconds: 2));
      expect(drafts.where((d) => d.$2 == 60 || d.$2 == 1.2), isEmpty,
          reason: 'neither the prescription nor a rewritten value is saved');
    });

    testWidgets('once fixed, the set logs exactly what is shown', (t) async {
      await pumpRow(t);
      await typeInto(t, 0, '1,200');
      await logSet(t);
      expect(logged, 0);
      await t.enterText(field(0), '120,5');
      await t.pump();
      await logSet(t);
      expect(logged, 1);
      expect(weightKg, 120.5);
    });
  });

  // ── Delayed draft (owner instruction, 2026-12-06) ─────────────────────────
  // A draft is saved 600 ms after the last edit. A member who pauses on an
  // unfinished decimal ("1," or "1.") must not have it saved as the number 1.
  group('an unfinished decimal is never saved', () {
    Future<void> step(WidgetTester t, String text, Duration pause) async {
      await t.enterText(field(0), text);
      await t.pump(pause);
    }

    const quick = Duration(milliseconds: 100);
    const pause = Duration(seconds: 1); // longer than the 600 ms draft delay

    for (final sep in [',', '.']) {
      testWidgets('"1$sep", a pause, then "200": no draft of 1, nothing logged', (t) async {
        await pumpRow(t);
        await step(t, '1', quick);
        await step(t, '1$sep', pause);
        expect(drafts, isEmpty,
            reason: 'THE edge: "1$sep" was saved as the draft weight 1 kg');
        await step(t, '1${sep}2', quick);
        await step(t, '1${sep}20', quick);
        await step(t, '1${sep}200', pause);
        expect(drafts.map((d) => d.$2), isNot(contains(1.0)));
        expect(drafts, isEmpty, reason: '"1${sep}200" cannot be read either');
        expect(textOf(t, 0), '1${sep}200', reason: 'shown as typed');
        await logSet(t);
        expect(logged, 0);
      });

      testWidgets('"62$sep" is not logged as 62 (it is unfinished)', (t) async {
        await pumpRow(t);
        await t.enterText(field(0), '62$sep');
        await t.pump();
        await logSet(t);
        expect(logged, 0);
        expect(find.textContaining('"62$sep"'), findsOneWidget);
      });

      testWidgets('control: "62${sep}5" typed with pauses is drafted and logged as 62.5', (t) async {
        await pumpRow(t);
        await step(t, '6', quick);
        await step(t, '62', pause);
        await step(t, '62$sep', pause);
        await step(t, '62${sep}5', pause);
        expect(drafts.map((d) => d.$2).toList(), [62.0, 62.5],
            reason: 'each finished number is drafted; the unfinished one is not');
        await logSet(t);
        expect(logged, 1);
        expect(weightKg, 62.5);
      });
    }
  });
}
