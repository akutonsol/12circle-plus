// Mission 15 · /goals › Update progress: the value the member typed.
//
// New Goal now reads its numbers as the shared decimal fields do ("72,5" is
// 72.5; "70kg", "-5", "1,200" are refused, quoted). Update progress, on the
// same screen, still used `double.tryParse`: it refused "72,5" from a
// comma-decimal keyboard and accepted "-5". It also prefilled the current
// value with `toString()`, so a stored 72.333333 opened as text that the
// shared reader refuses. (Independent review, mission 15.)
//
// Harness: the screen with a fake GoalService, as in
// m15_progress_goal_create_numbers_test.dart.
import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/goals/data/goal_service.dart';
import 'package:circle_fitness/features/goals/data/models/goal.dart';
import 'package:circle_fitness/features/goals/domain/goal_provider.dart';
import 'package:circle_fitness/features/goals/presentation/goals_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeGoals implements GoalService {
  _FakeGoals(this.current);
  final double? current;
  final updates = <double>[];

  @override
  Future<List<Goal>> getMyGoals() async => [
        Goal(
          id: 'goal-1', clientId: 'me', coachId: null, title: 'Cut for summer',
          type: 'weight_loss', startValue: 80, currentValue: current,
          targetValue: 72, unit: 'kg', targetDate: null, status: 'active',
          completedAt: null, createdAt: DateTime.utc(2026, 11, 1),
        ),
      ];

  @override
  // What updateProgressFor (an extension) calls once the owner checks pass.
  Future<bool> updateProgress(String id, double currentValue) async {
    updates.add(currentValue);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<_FakeGoals> _openUpdate(WidgetTester tester, {double? current = 76}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(800, 1600);
  addTearDown(tester.view.reset);
  final svc = _FakeGoals(current);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      currentUserProvider.overrideWithValue(null),
      goalServiceProvider.overrideWithValue(svc),
    ],
    child: const MaterialApp(home: GoalsScreen()),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.byIcon(Icons.more_horiz).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Update progress'));
  await tester.pumpAndSettle();
  return svc;
}

Finder get _field => find.descendant(
    of: find.byType(AlertDialog), matching: find.byType(TextField));

Future<void> _save(WidgetTester tester) async {
  await tester.tap(find.descendant(
      of: find.byType(AlertDialog), matching: find.text('Save')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('"72,5" is read as 72.5', (tester) async {
    final svc = await _openUpdate(tester);
    await tester.enterText(_field, '72,5');
    await _save(tester);
    expect(svc.updates, [72.5],
        reason: 'THE defect: refused, while New Goal reads it as 72.5');
  });

  for (final bad in ['-5', '70kg', '1,200', 'abc']) {
    testWidgets('"$bad" is refused, quoted, and nothing is saved', (tester) async {
      final svc = await _openUpdate(tester);
      await tester.enterText(_field, bad);
      await _save(tester);
      expect(svc.updates, isEmpty);
      expect(find.textContaining('"$bad"'), findsOneWidget,
          reason: 'the message quotes what was typed');
      expect(tester.widget<TextField>(_field).controller!.text, bad);
    });
  }

  testWidgets('a stored 72.333333 opens as 72.33 and, untouched, saves as stored',
      (tester) async {
    final svc = await _openUpdate(tester, current: 72.333333);
    expect(tester.widget<TextField>(_field).controller!.text, '72.33');
    await _save(tester);
    expect(svc.updates, [72.333333],
        reason: 'batch-3 review: the rounding is for display only');
  });

  testWidgets('the field has the decimal keyboard', (tester) async {
    await _openUpdate(tester);
    expect(tester.widget<TextField>(_field).keyboardType, decimalKeyboard);
  });

  testWidgets('POSITIVE CONTROL: the current value saves as it was', (tester) async {
    final svc = await _openUpdate(tester);
    await _save(tester);
    expect(svc.updates, [76]);
  });
}
