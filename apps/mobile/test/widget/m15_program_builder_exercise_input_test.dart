// Mission 15 · the coach's "Add exercise" dialog refuses a rest or a load it
// cannot store as written.
//
// Rest went through `int.tryParse` unchecked: "-60" was stored (migration 119
// only type-checks it), and the client's decoder (`optionalInt(min: 0)`) then
// threw for the WHOLE program, so one typo emptied the client's plan. A load of
// "62,5" (a comma decimal) or "62kg" became null — "no prescribed load" — with
// no word to the coach, and the load field had no decimal key on iOS.
import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/program_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server
      ..seed('workout_programs', memberA, [
        {
          'id': 'prog-1',
          'name': 'Plan of A',
          'duration_weeks': 8,
          'program_workouts': [
            {'count': 1}
          ],
        }
      ])
      ..seed('program_workouts', memberA, [
        {
          'id': 'w-1',
          'title': 'Session of A',
          'week_number': 1,
          'day_of_week': 'Monday',
          'exercises': const <Map<String, Object?>>[],
        }
      ]);
    await signInAs(memberA);
  });

  Future<void> frames(WidgetTester t, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Finder hinted(String hint) =>
      find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == hint);
  Finder dialog() => find.byType(AlertDialog);
  Finder dlgField(int i) =>
      find.descendant(of: dialog(), matching: find.byType(TextField)).at(i);

  /// A's builder → Add Workout → the "Add exercise" dialog, named.
  Future<void> openDialog(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(currentUserProvider, (_, __) {});
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: ProgramLibraryScreen())));
    await pumpUntil(t, () => find.text('Plan of A').evaluate().isNotEmpty, what: 'library');
    await frames(t);
    await t.tap(find.text('Plan of A'));
    await pumpUntil(t, () => find.text('Session of A').evaluate().isNotEmpty, what: 'day');
    await frames(t);
    await t.tap(find.text('Add Workout'));
    await frames(t);
    await t.enterText(hinted('e.g. Upper Body Push'), 'Push');
    await t.tap(find.text('Add').last);
    await frames(t);
    expect(find.text('Add exercise'), findsOneWidget, reason: 'premise: the dialog');
    await t.enterText(dlgField(0), 'Bench Press');
    await t.enterText(dlgField(1), '3');
    await t.enterText(dlgField(2), '8');
    await frames(t, 1);
  }

  Future<void> add(WidgetTester t) async {
    await t.tap(find.descendant(of: dialog(), matching: find.text('Add')));
    await frames(t);
  }

  void refused(String what) {
    expect(find.text('Add exercise'), findsOneWidget,
        reason: 'THE defect: $what was accepted');
    expect(find.descendant(of: dialog(), matching: find.textContaining('Check the')),
        findsOneWidget, reason: 'and the coach is told why');
  }

  for (final rest in ['-60', '1.5', '90s']) {
    testWidgets('rest "$rest" is refused, not stored', (t) async {
      await openDialog(t);
      await t.enterText(dlgField(3), rest);
      await add(t);
      refused('rest "$rest"');
      expect(find.descendant(of: dialog(), matching: find.textContaining('"$rest"')),
          findsOneWidget);
    });
  }

  for (final load in ['62kg', '-5', '1,200', 'abc']) {
    testWidgets('load "$load" is refused, not saved as no load', (t) async {
      await openDialog(t);
      await t.enterText(dlgField(4), load);
      await add(t);
      refused('load "$load"');
    });
  }

  testWidgets('a comma-decimal load and a rest are kept as written', (t) async {
    await openDialog(t);
    await t.enterText(dlgField(3), '90');
    await t.enterText(dlgField(4), '62,5');
    await add(t);
    expect(find.text('Add exercise'), findsNothing, reason: 'accepted');
    expect(find.textContaining('Bench Press  ·  3×8  ·  62.5kg  ·  90s'), findsOneWidget,
        reason: 'THE defect: "62,5" became no prescribed load');
  });

  testWidgets('control: the default rest is kept; blank rest and load are none', (t) async {
    await openDialog(t);
    await add(t);
    expect(find.text('Add exercise'), findsNothing);
    expect(find.text('Bench Press  ·  3×8  ·  60s'), findsOneWidget, reason: 'the 60 s default');
    await t.tap(find.text('Add').last);
    await frames(t);
    await t.enterText(dlgField(0), 'Row');
    await t.enterText(dlgField(3), '');
    await add(t);
    expect(find.text('Add exercise'), findsNothing);
    expect(find.text('Row  ·  3×10'), findsOneWidget, reason: 'no rest, no load');
  });

  testWidgets('the load field offers a decimal key', (t) async {
    await openDialog(t);
    expect(t.widget<TextField>(dlgField(4)).keyboardType, decimalKeyboard);
  });
}
