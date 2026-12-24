// M15 · /goals › New Goal: the Start and Target the member typed.
//
// Before the fix the sheet read them with `double.tryParse`, so a value it
// could not read ("70kg", or "72,5" from a comma-decimal keyboard) was sent as
// no value at all and the goal was created without it, while "Update progress"
// on the same screen refused the same text with "Enter a number, like 72.5.".
//
// Harness: the screen with a fake GoalService, as in goal_actions_failure_test.
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/goals/data/goal_service.dart';
import 'package:circle_fitness/features/goals/data/models/goal.dart';
import 'package:circle_fitness/features/goals/domain/goal_provider.dart';
import 'package:circle_fitness/features/goals/presentation/goals_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Created {
  _Created(this.title, this.start, this.target);
  final String title;
  final double? start;
  final double? target;
}

class _FakeGoals implements GoalService {
  final created = <_Created>[];

  @override
  Future<List<Goal>> getMyGoals() async => const [];

  @override
  Future<bool> createGoal({
    required String? owner,
    required String title,
    required String type,
    double? startValue,
    double? targetValue,
    String unit = '',
    DateTime? targetDate,
  }) async {
    created.add(_Created(title, startValue, targetValue));
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _screen(GoalService svc) => ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(null),
        goalServiceProvider.overrideWithValue(svc),
      ],
      child: const MaterialApp(home: GoalsScreen()),
    );

/// The New Goal sheet's fields, in order: title, Start, Target, unit.
Finder _field(int i) => find.byType(TextField).at(i);

Future<void> _fill(WidgetTester tester,
    {required String start, required String target}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(800, 1600);
  addTearDown(tester.view.reset);
  await tester.tap(find.text('New Goal'));
  await tester.pumpAndSettle();
  await tester.enterText(_field(0), 'Cut for summer');
  await tester.enterText(_field(1), start);
  await tester.enterText(_field(2), target);
  await tester.pump();
}

Future<void> _create(WidgetTester tester) async {
  await tester.tap(find.text('Create Goal'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('"70kg" as Target: refused with a message, nothing created',
      (tester) async {
    final svc = _FakeGoals();
    await tester.pumpWidget(_screen(svc));
    await tester.pumpAndSettle();
    await _fill(tester, start: '80', target: '70kg');
    await _create(tester);

    expect(svc.created, isEmpty,
        reason: 'THE defect: the goal was created with no target');
    expect(find.text('Check the Target. Enter a number, like 72.5.'),
        findsOneWidget);
    expect(find.text('Create Goal'), findsOneWidget, reason: 'the sheet stays open');
    expect(find.widgetWithText(TextField, '70kg'), findsOneWidget,
        reason: 'what was typed is kept, not rewritten');
  });

  testWidgets('"abc" as Start: refused with a message, nothing created',
      (tester) async {
    final svc = _FakeGoals();
    await tester.pumpWidget(_screen(svc));
    await tester.pumpAndSettle();
    await _fill(tester, start: 'abc', target: '70');
    await _create(tester);

    expect(svc.created, isEmpty);
    expect(find.text('Check the Start. Enter a number, like 72.5.'),
        findsOneWidget);
  });

  testWidgets('"72,5" as Start is read as 72.5', (tester) async {
    final svc = _FakeGoals();
    await tester.pumpWidget(_screen(svc));
    await tester.pumpAndSettle();
    await _fill(tester, start: '72,5', target: '68.5');
    await _create(tester);

    expect(svc.created, hasLength(1));
    expect(svc.created.single.start, 72.5,
        reason: 'THE defect: a comma decimal was sent as no start');
    expect(svc.created.single.target, 68.5);
    expect(find.text('Create Goal'), findsNothing);
  });

  testWidgets('POSITIVE CONTROL: empty Start and Target are allowed (optional)',
      (tester) async {
    final svc = _FakeGoals();
    await tester.pumpWidget(_screen(svc));
    await tester.pumpAndSettle();
    await _fill(tester, start: '', target: '');
    await _create(tester);

    expect(svc.created, hasLength(1));
    expect(svc.created.single.start, isNull);
    expect(svc.created.single.target, isNull);
  });
}
