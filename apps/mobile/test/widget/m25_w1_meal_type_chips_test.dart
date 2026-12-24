import 'dart:ui' show Tristate;

import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/member_switch_server.dart';

// Mission 25 · W1 · the Nutrition overview's Log Meal sheet: its meal-type
// chips (nutrition_screen.dart, _AddMealSheet).
//
// EA-I4-08 (REVIEW_I4_ERRORS_A11Y §2 I4-08), this sheet's part: the chips are
// one exclusive choice, drawn chosen by fill and colour only. A screen reader
// heard "Breakfast", "Lunch"… with no role and no word of which was chosen.
// Each is now a button that says whether it is selected — flags only, no new
// words, as the Meals sheet's chips (M19 · NP-11) and intake's _YesNoBtn
// (M24 · EA-I4-04).
//
// EA-I4-13 (§2 I4-13): the chips sat in a fixed 36 dp strip, so from about
// 1.3x their words were cut off at the bottom — with no overflow error, so
// the M17 fit tests could not see it. The strip is now a ChipStrip (M17 ·
// UX-48, as the Meals sheet's own strip, UX-51): 36 while the text fits,
// taller only when it needs to be. At 1x nothing moves.
//
// The real screen and sheet over a fake PostgREST (MemberSwitchServer). MOCKED.
// HOW TO SEE IT FAIL: nutrition_screen.dart from mission25/impl/W1/before/.

/// AOSP's font scaling table for 200% (Android 14), as
/// m24_i3_c3r4_availability_list_clears_add_slot_test.dart has it.
class _Aosp20 extends TextScaler {
  const _Aosp20();
  static const _from = <double>[8, 10, 12, 14, 18, 20, 24, 30, 100];
  static const _to = <double>[16, 20, 24, 26, 30, 34, 36, 38, 100];

  @override
  double scale(double fontSize) {
    if (fontSize <= _from.first) return fontSize * _to.first / _from.first;
    if (fontSize >= _from.last) return fontSize * _to.last / _from.last;
    var i = 1;
    while (_from[i] < fontSize) {
      i++;
    }
    final f0 = _from[i - 1], f1 = _from[i];
    return _to[i - 1] + (fontSize - f0) / (f1 - f0) * (_to[i] - _to[i - 1]);
  }

  @override
  double get textScaleFactor => 2.0;

  @override
  bool operator ==(Object other) => other is _Aosp20;

  @override
  int get hashCode => (_Aosp20).hashCode;
}

const _labels = ['Breakfast', 'Lunch', 'Dinner', 'Snack', 'Protein Shake'];

void main() {
  final server = MemberSwitchServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
    });
    await signInAs(memberA);
  });

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The Log Meal sheet, open, on a 390 dp phone at [scale] (or [scaler]).
  Future<void> openSheet(WidgetTester t,
      {double scale = 1, TextScaler? scaler}) async {
    fitWindow(t, 390, 844, scale);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      builder: scaler == null
          ? null
          : (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(textScaler: scaler),
              child: child!),
      home: const NutritionScreen(),
    )));
    await settle(t);
    await t.tap(find.text('Log Meal').first);
    await settle(t);
    expect(find.text('Breakfast'), findsOneWidget,
        reason: 'premise: the sheet is open on its meal-type chips');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// The sheet: the only horizontal list on it is the chips' strip.
  Finder sheet() => find.byType(DraggableScrollableSheet);

  /// The horizontal list the chips are in.
  Finder strip() => find.descendant(
      of: sheet(),
      matching: find.byWidgetPredicate(
          (w) => w is ListView && w.scrollDirection == Axis.horizontal));

  /// The height the strip is given.
  double stripHeight(WidgetTester t) => t.getSize(strip()).height;

  group('EA-I4-08 · each chip says whether it is the chosen meal type', () {
    testWidgets('Breakfast is chosen when the sheet opens', (t) async {
      final semantics = t.ensureSemantics();
      await openSheet(t);
      for (final label in _labels) {
        // The strip is a lazy list: bring the chip into view first.
        await t.scrollUntilVisible(find.text(label), 60,
            scrollable: find.descendant(
                of: strip(), matching: find.byType(Scrollable)));
        final node = t.getSemantics(find.text(label));
        final flags = node.flagsCollection;
        expect(flags.isButton, isTrue,
            reason: 'THE defect: "$label" had no button role');
        expect(flags.isSelected, isNot(Tristate.none),
            reason: 'THE defect: "$label" said nothing of being chosen');
        expect(flags.isSelected,
            label == 'Breakfast' ? Tristate.isTrue : Tristate.isFalse,
            reason: 'only the chosen type is selected');
        expect(node.label, label,
            reason: 'no new words: its name is the label drawn');
      }
      semantics.dispose();
      await close(t);
    });

    testWidgets('choosing Lunch moves the selection, and only it', (t) async {
      final semantics = t.ensureSemantics();
      await openSheet(t);
      await t.tap(find.text('Lunch'));
      await settle(t, 4);
      Tristate selected(String label) =>
          t.getSemantics(find.text(label)).flagsCollection.isSelected;
      expect(selected('Lunch'), Tristate.isTrue);
      expect(selected('Breakfast'), Tristate.isFalse);
      semantics.dispose();
      await close(t);
    });
  });

  group('EA-I4-13 · the chips are not cut off at large text', () {
    for (final (name, scale, scaler) in <(String, double, TextScaler?)>[
      ('1.3x', 1.3, null),
      ('2.0x', 2.0, null),
      ('AOSP 2.0 (non-linear)', 1.0, const _Aosp20()),
    ]) {
      testWidgets('at $name, every chip shows its whole line', (t) async {
        await openSheet(t, scale: scale, scaler: scaler);
        expect(t.takeException(), isNull);
        // THE defect: the words were cut off by the fixed 36 dp strip.
        expectStripTextNotClipped(t, sheet());
        expect(stripHeight(t), greaterThan(36),
            reason: 'the strip grows with its text');
        await close(t);
      });
    }

    testWidgets('control: at 1x the strip is 36, as before', (t) async {
      await openSheet(t);
      expect(stripHeight(t), 36);
      expectStripTextNotClipped(t, sheet());
      await close(t);
    });
  });
}
