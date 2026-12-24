import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2 · EA-I4-08, the progress_screen.dart part
// (item4/REVIEW_I4_ERRORS_A11Y.md §2 I4-08).
//
// Body Progress › Photos › Progress Gallery's Filter menu marks the side
// shown with a check icon (an empty circle for the others): the choice is
// drawn, not announced — every item read "All photos", "Front", "Side",
// "Back", button, with nothing saying which is in force.
//
// Each item now carries the selected state (flags only: the item's name
// stays its drawn text, nothing moves), as the screen's tabs and the
// LBS/KG toggle already do (M18 · NP-11). The screen's other selectables
// already had it; see notes.md.
//
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W2/before/.

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
      'progress_photo_logs': {memberA: []},
    });
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openFilter(WidgetTester t) async {
    final filter = find.byTooltip('Filter');
    expect(filter, findsOneWidget, reason: 'premise: the gallery filter');
    await t.ensureVisible(filter);
    await t.pump();
    await t.tap(filter);
    await t.pumpAndSettle();
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// [name] in the open Filter menu (the Photos tab draws "Side" too).
  Finder menuText(String name) => find.descendant(
      of: find.byType(PopupMenuItem<String>), matching: find.text(name));

  /// The menu item's merged node: its role, name and selected state.
  void expectItem(WidgetTester t, String name, {required bool selected}) {
    final node = t.getSemantics(menuText(name));
    expect(node.label, name, reason: 'its name is its drawn text');
    expect(node.flagsCollection.isButton, isTrue, reason: 'premise: a button');
    expect(node.flagsCollection.isSelected,
        selected ? Tristate.isTrue : Tristate.isFalse,
        reason: selected
            ? 'THE defect: "$name" is the filter in force and did not say so'
            : 'THE defect: "$name" had no selected state at all');
  }

  testWidgets(
      'THE defect: the Filter menu says which side is shown — "All photos" '
      'when it opens', (t) async {
    final semantics = t.ensureSemantics();
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: ProgressScreen(initialTab: 2))));
    await settle(t);
    await openFilter(t);
    expectItem(t, 'All photos', selected: true);
    for (final s in const ['Front', 'Side', 'Back']) {
      expectItem(t, s, selected: false);
    }

    // Choosing Side moves it.
    await t.tap(menuText('Side'));
    await t.pumpAndSettle();
    expect(find.text('No side photos'), findsOneWidget,
        reason: 'premise: the filter took');
    await openFilter(t);
    expectItem(t, 'Side', selected: true);
    expectItem(t, 'All photos', selected: false);
    await t.tapAt(const Offset(5, 5)); // dismiss
    await t.pumpAndSettle();
    expect(reported, isEmpty);
    semantics.dispose();
    await close(t);
  });
}
