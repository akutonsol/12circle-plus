import 'dart:ui' show SemanticsAction, Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-43 · Continuous Coaching's week-feedback card at large text
// and on narrow phones.
//
// Found by a fit-matrix sweep of the routed screens no fit test covered
// (cplus-run/mission17/ux43/probe_unswept_v1.log, _v3.log: Classes with
// classes in it, Grocery List, Terms, the booking hand-off and the program
// picker fit; Upgrade's "Current" pill overflows 13 px at 320 dp 3x only —
// recorded, not changed). With a program picked, the feedback card overflowed
// on every phone at every size in the test font:
//  * its header — "WEEK FEEDBACK", a Spacer, "Completed week" and the week
//    picker in one Row (continuous_coaching_screen.dart:172);
//  * from 2x (1.3x at 320 dp), "Pain reported" beside a Spacer and its switch
//    (:186).
// The header is a SpreadWrap (UX-21/22, as Weekly Review's week line): the
// title at the left, and "Completed week" with its picker at the right, under
// the title when they do not fit, and the label above the picker when even
// those two do not. "Pain reported" takes the rest of its line and wraps.
// Nothing is shrunk.
//
// Harness: the real screen signed in as a coach over the row-checking
// PostgREST, one program, picked. MOCKED.
// HOW TO SEE IT FAIL: continuous_coaching_screen.dart from
// cplus-run/mission17/before_copies/ux43/ (failfirst/m17_ux43_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000ux043';

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    server.reads['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': _uid},
    ];
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> openPicked(WidgetTester t) async {
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const ContinuousCoachingScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
          id: _uid,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-11-01T00:00:00Z',
        )),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 250));
    }
    await t.tap(find.text('Strength block'));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: the feedback card fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 4, s);
        await openPicked(t);
        expect(find.text('WEEK FEEDBACK'), findsOneWidget, reason: 'premise');
        expect(find.text('Pain reported'), findsOneWidget, reason: 'premise');
        expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
            reason: 'THE defect: a row of the feedback card overflowed');
        expectTextNotShrunk(t, find.byType(Router<Object>), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(Router<Object>));
        await close(t);
      });
    }
  }

  // Control: at 1x on a wide phone (860 dp in the test font is about 430 dp
  // in a real one) the card reads as before — title at the left, the label
  // and the picker together at the right of the same line, the switch at the
  // right of "Pain reported".
  testWidgets('control at 1x (860 dp): the card as before', (t) async {
    fitWindow(t, 860, 3000, 1.0);
    await openPicked(t);
    final title = t.getRect(find.text('WEEK FEEDBACK'));
    final label = t.getRect(find.text('Completed week'));
    final picker = t.getRect(find.byType(DropdownButton<int>));
    final card = t.getRect(find
        .ancestor(
            of: find.text('WEEK FEEDBACK'), matching: find.byType(Container))
        .first);
    expect((label.center.dy - title.center.dy).abs(), lessThan(14),
        reason: 'one line');
    expect(label.left, greaterThan(title.right));
    expect(picker.left, greaterThanOrEqualTo(label.right));
    expect(picker.left - label.right, lessThan(16),
        reason: 'the label sits by its picker');
    expect(card.right - picker.right, lessThan(24),
        reason: 'the picker at the right of the card');
    final pain = t.getRect(find.text('Pain reported'));
    final sw = t.getRect(find.byType(Switch));
    expect((pain.center.dy - sw.center.dy).abs(), lessThan(8));
    expect(card.right - sw.right, lessThan(24));
    await close(t);
  });

  // M17 · UX-56: the switch had no name — a screen reader said "switch, off"
  // with nothing about what it was. Merged with the label drawn beside it.
  testWidgets(
      '"Pain reported" is one switch a screen reader names, with its state',
      (t) async {
    fitWindow(t, 860, 3000, 1.0);
    await openPicked(t);
    expect(find.text('Pain reported'), findsOneWidget, reason: 'premise');
    final f = find.semantics.byPredicate((n) {
      final d = n.getSemanticsData();
      return d.label == 'Pain reported' &&
          d.flagsCollection.isToggled != Tristate.none;
    });
    expect(f, findsOne, reason: 'no switch named "Pain reported"');
    expect(
        f.evaluate().single.getSemanticsData().hasAction(SemanticsAction.tap),
        isTrue,
        reason: 'a screen reader cannot press it');
    await close(t);
  });
}
