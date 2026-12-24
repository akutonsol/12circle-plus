// Mission 15 · workout engine (round 2, finding 6): the workout sheet's
// "Estimated minutes" went through `int.tryParse(...) ?? 45`. "1h" or "50.5"
// saved 45 without a word; "-30" and "0" were stored, and the client's cards
// read "~-30 min". It is the field beside rest and load (W-4), same class.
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

  Future<void> openSheet(WidgetTester t) async {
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
    expect(find.widgetWithText(TextField, '45'), findsOneWidget,
        reason: 'premise: the minutes field, prefilled');
  }

  Future<void> save(WidgetTester t, String text) async {
    await t.enterText(find.widgetWithText(TextField, '45'), text);
    await frames(t, 1);
    await t.tap(find.text('Save workout'));
    await frames(t);
  }

  List<Map> saved() => [
        for (final w in server.writesTo('program_workouts'))
          if (w.method == 'POST') w.body
      ];

  for (final text in ['-30', '0', '1h', '50.5']) {
    testWidgets('"$text" minutes is refused, not saved', (t) async {
      await openSheet(t);
      await save(t, text);
      expect(find.text('Save workout'), findsOneWidget,
          reason: 'THE defect: the sheet closed and saved');
      expect(saved(), isEmpty);
      expect(find.textContaining('estimated minutes'), findsOneWidget,
          reason: 'the coach is told why');
      expect(find.widgetWithText(TextField, text), findsOneWidget,
          reason: 'what was typed is kept');
    });
  }

  // Mission 16 (minor-6): "1000" is a whole number; it was called "not a
  // whole number". It is still refused (three digits at most).
  // (Worded "has too many digits: use at most 3" after the review: "too
  // large" was wrong for "0050".)
  testWidgets('"1000" minutes is refused as too many digits, not as "not whole"', (t) async {
    await openSheet(t);
    await save(t, '1000');
    expect(saved(), isEmpty);
    expect(find.textContaining('too many digits: use at most 3'), findsOneWidget,
        reason: 'the coach is told the real problem');
    expect(find.textContaining('not a whole number'), findsNothing,
        reason: 'THE defect: 1000 was called not a whole number');
  });

  testWidgets('control: 50 minutes is saved as 50', (t) async {
    await openSheet(t);
    await save(t, '50');
    await frames(t);
    expect(find.text('Save workout'), findsNothing);
    expect(saved().single['estimated_minutes'], 50);
  });

  testWidgets('control: left blank, the default 45 is saved', (t) async {
    await openSheet(t);
    await save(t, '');
    await frames(t);
    expect(saved().single['estimated_minutes'], 45);
  });
}
