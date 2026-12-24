import 'dart:ui' show SemanticsAction, Tristate;

import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · review of UX-6 (UI/shell reviewer F2) · Rate Your Coach: the
// five stars.
//
// Each star sat in a 44 dp wide slot, but only its 36 dp icon took a tap (the
// slot's padding does not), and no star had a name or a button role: a
// screen reader heard five unlabelled images. UX-6 then scaled the row down
// to fit a 320 dp phone (0.87: about 31 dp stars). Now each star is a
// 44 × 44 button named "1 star" … "5 stars" (the chosen one selected), drawn
// at its own size; on a phone under 360 dp the dialog keeps less margin
// (16 dp, not 40) so the row fits without scaling. Wider phones are
// unchanged (the controls).
//
// MOCKED: fake PostgREST; the dialog opened directly (as
// m17_keyboard_dialogs_test.dart).
// HOW TO SEE IT FAIL: home_screen.dart from
// cplus-run/mission17/before_copies/revui2/ (failfirst/m17_revui2_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017e2';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> open(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
              onPressed: () => showRateCoachDialogForTest(context, 'coach-1'),
              child: const Text('open')),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Finder stars() => find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byWidgetPredicate((w) =>
          w is Icon &&
          (w.icon == Icons.star_rounded ||
              w.icon == Icons.star_outline_rounded)));

  String name(int n) => n == 1 ? '1 star' : '$n stars';

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    testWidgets('$w dp: five named 44 × 44 star buttons, drawn whole',
        (t) async {
      final handle = t.ensureSemantics();
      fitWindow(t, w, h, 1.0);
      final seen = recordOverflows();
      await open(t);
      expect(stars(), findsNWidgets(5), reason: 'premise: the stars');
      expect(overflowsIn(t, seen, find.byType(AlertDialog)), isEmpty);
      for (var n = 1; n <= 5; n++) {
        final node = find.bySemanticsLabel(name(n));
        expect(node, findsOneWidget,
            reason: 'THE defect: the star had no name');
        final data = t.getSemantics(node).getSemanticsData();
        expect(data.flagsCollection.isButton, isTrue,
            reason: 'THE defect: not announced as a button');
        expect(data.hasAction(SemanticsAction.tap), isTrue);
        final r = t.getRect(node);
        expect(r.width, greaterThanOrEqualTo(44),
            reason: 'THE defect: under the 44 dp target');
        expect(r.height, greaterThanOrEqualTo(44),
            reason: 'THE defect: under the 44 dp target');
      }
      // Drawn at their own size: not scaled down to fit.
      for (final e in stars().evaluate()) {
        expect(t.getSize(find.byWidget(e.widget)).width, closeTo(36, 0.01),
            reason: 'THE defect: the stars were scaled down');
      }
      expect(
          t
                  .getSemantics(find.bySemanticsLabel(name(5)))
                  .getSemanticsData()
                  .flagsCollection
                  .isSelected ==
              Tristate.isTrue,
          isTrue,
          reason: '5 is chosen when the dialog opens');
      handle.dispose();
    });
  }

  testWidgets('a tap at the edge of a star\'s slot chooses it', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await open(t);
    // 2 dp inside the second star's slot, outside its icon.
    final icon = t.getRect(stars().at(1));
    await t.tapAt(Offset(icon.left - 2, icon.center.dy));
    await t.pump();
    final icons = t.widgetList<Icon>(stars()).map((i) => i.icon).toList();
    expect(
        icons,
        [
          Icons.star_rounded,
          Icons.star_rounded,
          Icons.star_outline_rounded,
          Icons.star_outline_rounded,
          Icons.star_outline_rounded,
        ],
        reason: 'THE defect: the slot\'s edge took no tap');
  });

  testWidgets('control: a tap on a star still sets the rating', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await open(t);
    await t.tap(stars().at(2));
    await t.pump();
    final filled = t
        .widgetList<Icon>(stars())
        .where((i) => i.icon == Icons.star_rounded)
        .length;
    expect(filled, 3);
  });

  testWidgets('control: at 390 dp the dialog keeps its 40 dp margin',
      (t) async {
    fitWindow(t, 390, 844, 1.0);
    await open(t);
    // The Dialog fills the screen and insets its Material.
    final dialog = t.getRect(find
        .descendant(of: find.byType(Dialog), matching: find.byType(Material))
        .first);
    expect(dialog.left, closeTo(40, 0.5));
  });
}
