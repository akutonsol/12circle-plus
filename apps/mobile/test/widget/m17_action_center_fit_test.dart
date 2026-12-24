// Mission 17 · UX-62 · the Action Center at every phone and text size.
//
// The member's action items (set by their coach) had no fit test. This runs
// the screen with a pending and a completed item — long titles, a
// description, a due date and points — at 4 phones × 4 text sizes: no row
// overflows, no text is shrunk or cut.
//
// Harness: action_center_says_what_was_not_saved_test's (the member-switch
// PostgREST, member A signed in, the real screen and service). MOCKED.
import 'package:circle_fitness/features/action_items/presentation/action_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/member_switch_server.dart';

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

  Future<void> open(WidgetTester t) async {
    server.rows['action_items'] = {
      memberA: [
        {
          'id': 'i1',
          'client_id': memberA,
          'title': 'Walk thirty minutes after dinner every evening this week',
          'description': 'Keep the pace conversational; note how your knee '
              'feels afterwards in the check-in.',
          'category': 'accountability',
          'status': 'pending',
          'points': 250,
          'due_date': '2026-12-12',
          'created_at': '2026-11-20T08:00:00Z',
        },
        {
          'id': 'i2',
          'client_id': memberA,
          'title': 'Log every meal on Saturday, including the snacks',
          'category': 'nutrition',
          'status': 'completed',
          'points': 100,
          'completed_at': '2026-11-22T19:00:00Z',
          'created_at': '2026-11-19T08:00:00Z',
        },
      ],
    };
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ActionCenterScreen())));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: fits, nothing shrunk or cut', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 6, s);
        await open(t);
        expect(find.textContaining('Walk thirty minutes'), findsWidgets,
            reason: 'premise: the items drawn');
        expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
            reason: 'THE defect: a row overflowed');
        expectTextNotShrunk(t, find.byType(MaterialApp), s);
        expectNoTextClipped(t, find.byType(MaterialApp));
        await close(t);
      });
    }
  }
  // Post-review R6 F2: the indicator is drawn at its 36 dp minimum, not the
  // 56 dp box it sits in, so a figure kept inside up to 1.3x ran over the
  // stroke. Wherever the figure is drawn inside the ring, it fits inside it.
  for (final w in fitPhones.keys) {
    testWidgets(
        "$w dp at 1.3x: the day's figure is inside the ring only "
        'where it fits', (t) async {
      fitWindow(t, w, fitPhones[w]! * 6, 1.3);
      await open(t);
      final figure = find.text('50%');
      expect(figure, findsOneWidget, reason: 'premise: the figure drawn');
      final ring = find.byType(CircularProgressIndicator);
      final inRing = find.descendant(
          of: find.ancestor(of: ring, matching: find.byType(Stack)).first,
          matching: figure);
      if (inRing.evaluate().isNotEmpty) {
        final hole = t.getSize(ring).width - 2 * 6;
        expect(t.getSize(figure).width, lessThanOrEqualTo(hole),
            reason: 'THE defect: the figure runs over the ring');
      }
      await close(t);
    });
  }
  // Post-review R7 O5 said a screen reader would hear the day's figure twice
  // (once from the progress indicator, once from the text). On this code it
  // is heard once, in the header's merged label; this guard keeps it so.
  testWidgets("390 dp at 1x: a screen reader hears the day's figure once",
      (t) async {
    final handle = t.ensureSemantics();
    fitWindow(t, 390, fitPhones[390]! * 6, 1.0);
    await open(t);
    expect(find.text('50%'), findsOneWidget,
        reason: 'premise: the figure drawn');
    final heard = <String>[];
    bool visit(SemanticsNode n) {
      for (final s in [n.label, n.value]) {
        if (s.contains('50%')) heard.add(s);
      }
      n.visitChildren(visit);
      return true;
    }

    visit(
        t.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
    expect(heard, hasLength(1),
        reason: 'THE defect: the day\'s progress is read ${heard.length} '
            'times: $heard');
    handle.dispose();
    await close(t);
  });
}
