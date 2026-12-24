import 'dart:async';

import 'package:circle_fitness/features/action_items/presentation/action_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

/// M18 BK-7 · an action item's done / undone circle was a bare
/// `GestureDetector`: a screen reader found no name, no role and no checked
/// state (a pending item's circle has no child at all), and a second tap while
/// the first write was on the wire sent another. It is named from the screen's
/// own words ("mark that action item done" / "reopen that action item"),
/// carries its checked state, and ignores taps while its write is in flight.
/// (Its 32 dp size is not changed here: OD-M18-58.)
void main() {
  final server = MemberSwitchServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, {bool done = false}) async {
    server.rows['action_items'] = {
      memberA: [
        {
          'id': 'i1',
          'client_id': memberA,
          'title': 'Walk 5k',
          'status': done ? 'completed' : 'pending',
          'created_at': '2026-11-20T08:00:00Z',
        },
      ],
    };
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ActionCenterScreen())));
    await settle(t);
    expect(find.text('Walk 5k'), findsOneWidget, reason: 'premise');
    server.seen.clear();
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('a pending item\'s circle: "Mark Walk 5k done", unchecked',
      (t) async {
    final h = t.ensureSemantics();
    await open(t);
    final f = find.bySemanticsLabel('Mark Walk 5k done');
    expect(f, findsOneWidget);
    expect(
        t.getSemantics(f),
        isSemantics(
            isButton: true,
            hasCheckedState: true,
            isChecked: false,
            hasTapAction: true));
    h.dispose();
    await close(t);
  });

  testWidgets('a done item\'s circle: "Reopen Walk 5k", checked', (t) async {
    final h = t.ensureSemantics();
    await open(t, done: true);
    final f = find.bySemanticsLabel('Reopen Walk 5k');
    expect(f, findsOneWidget);
    expect(
        t.getSemantics(f),
        isSemantics(
            isButton: true,
            hasCheckedState: true,
            isChecked: true,
            hasTapAction: true));
    h.dispose();
    await close(t);
  });

  testWidgets('a second tap while the first is on the wire sends nothing',
      (t) async {
    await open(t);
    final hold = server.holds['PATCH action_items:$memberA'] = Completer();
    final tick = find
        .descendant(
            of: find.ancestor(
                of: find.text('Walk 5k'), matching: find.byType(Row)),
            matching: find.byType(GestureDetector))
        .last;
    await t.tap(tick);
    await settle(t, 2);
    await t.tap(tick, warnIfMissed: false);
    await settle(t, 2);
    hold.complete();
    await settle(t);
    expect(server.writes('action_items'), hasLength(1));
    await close(t);
  });

  // review_final FT-7: the screen reader's tap is performed, not only listed.
  testWidgets('the screen reader\'s tap marks the item done (one write)',
      (t) async {
    final h = t.ensureSemantics();
    await open(t);
    final node = t.getSemantics(find.bySemanticsLabel('Mark Walk 5k done'));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await settle(t);
    expect(server.writes('action_items'), hasLength(1));
    h.dispose();
    await close(t);
  });

  // review_final FL-6: each tile is keyed by its item, so a busy State stays
  // with its item when the list is re-read in another order.
  testWidgets('each tile is keyed by its item id', (t) async {
    await open(t);
    expect(find.byKey(const ValueKey('i1')), findsOneWidget);
    await close(t);
  });
}
