import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2b · D. REVIEW_W1 F4 (b): the Nutrition overview's meal row
// (nutrition_screen.dart `_MealTile`, M25 · NUM-07) reads a value that is not
// a finite number as none, and records it with the label
// `nutrition_logs.<column> <row id>`. W1's screen test checked no record, so
// a label without the row id was never caught. Today's totals (the service)
// record with the same label form, so the check here is that EVERY record
// names its row — the tile's included.
//
// REVIEW_W1 F4 (a): the Log Meal sheet's meal-type chips (M25 · EA-I4-08)
// are each wrapped in MergeSemantics, and no test showed that it matters:
// with it removed every W1 assertion still held (the list's own per-item
// boundary gathers the chip's flags and words into one node). What it
// guarantees is that each chip is ONE element by itself — its button role,
// its selected state and its words merged into the chip's own node, whatever
// encloses it — and that is pinned here.
//
// The real screen over a fake PostgREST (MemberSwitchServer). MOCKED.
// Both pin behaviour already in the code (they pass on BASE); the mutants
// impl/W2b/logs/mut_D_* show they are what they pin.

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
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  List<String> records() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') '${f.error}',
      ];

  testWidgets(
      "a meal row's unreadable value is recorded with the row's id "
      '(nutrition_logs.<column> <id>)', (t) async {
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {
        memberA: [
          {
            'id': 'meal-77',
            'user_id': memberA,
            'food_name': 'Oats',
            'meal_type': 'lunch',
            'logged_at': DateTime.now().toUtc().toIso8601String(),
            'calories': 'NaN',
            'protein': 'Infinity',
            'carbs': 10,
            'fat': 2,
          },
        ],
      },
    });
    await t.binding.setSurfaceSize(const Size(900, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: NutritionScreen())));
    await settle(t);
    expect(t.takeException(), isNull);
    expect(find.text('0 kcal'), findsOneWidget,
        reason: "premise: the meal's row is drawn, its calories as none");
    expect(find.text('P: 0g'), findsOneWidget, reason: 'premise');

    final got = records();
    expect(got, isNotEmpty, reason: 'premise: the values were recorded');
    expect(
        got.where((r) =>
            !r.contains('nutrition_logs.calories meal-77 ') &&
            !r.contains('nutrition_logs.protein meal-77 ')),
        isEmpty,
        reason: 'every record names the table, column and row: $got');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  });

  testWidgets(
      'the Log Meal chips: each is one element of its own (merged: role, '
      'state and words in the chip\'s own node)', (t) async {
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
    });
    final semantics = t.ensureSemantics();
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: NutritionScreen())));
    await settle(t);
    await t.tap(find.text('Log Meal').first);
    await settle(t);
    for (final label in const ['Breakfast', 'Lunch']) {
      final node = t.getSemantics(find.text(label));
      expect(node.label, label, reason: 'premise: the chip\'s node');
      expect(node.flagsCollection.isButton, isTrue, reason: 'premise');
      expect(node.mergeAllDescendantsIntoThisNode, isTrue,
          reason: '"$label" is not one element of its own: without '
              'MergeSemantics its role, state and words are gathered only by '
              'whatever node encloses it');
    }
    semantics.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  });
}
