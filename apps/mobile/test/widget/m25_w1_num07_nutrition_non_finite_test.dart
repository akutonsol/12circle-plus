import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/meal_row_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';

// Mission 25 · W1 · NUM-07 (REVIEW_I4_NUMERIC §1) · nutrition_logs' numbers.
//
// `nutrition_logs.calories/protein/carbs/fat` are unconstrained `numeric`
// (006:10-13) and the member owns the rows (003:141, FOR ALL), so through the
// API a row can hold NaN or ±Infinity — which PostgREST sends as the strings
// "NaN"/"Infinity" — or a huge value such as 1e400, which it sends as a
// number Dart decodes as Infinity (F2). Then:
//   * today's totals (NutritionService._todayTotalsOf, read by Nutrition,
//     Meals and Activity) cast `as num?`: a string threw, and all three
//     screens showed the failure state all day; a 1e400 summed to Infinity,
//     and Activity's `.round()` threw in build;
//   * a meal's row on Nutrition (_MealTile) and on Meals (MealRowTile) threw
//     building (the cast, or `.round()` of Infinity).
// A value that is not a finite number is now what a missing one already is
// at each site: 0 (`?? 0`), recorded with its row. Nothing else changes.
//
// The fake: MemberSwitchServer, whose rows are sent as JSON. `_Huge` turns
// the string "__1e400__" in a nutrition_logs answer into the bare JSON
// number 1e400, as PostgREST would send such a stored value. MOCKED.
// HOW TO SEE IT FAIL: nutrition_service.dart, nutrition_screen.dart and
// meal_row_tile.dart from mission25/impl/W1/before/.

const _huge = '__1e400__';

class _Huge extends MemberSwitchServer {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await super.send(request);
    if (request.method != 'GET' ||
        !request.url.path.endsWith('/nutrition_logs')) {
      return res;
    }
    final text =
        (await res.stream.bytesToString()).replaceAll('"$_huge"', '1e400');
    return http.StreamedResponse(
        Stream.value(utf8.encode(text)), res.statusCode,
        request: request, headers: res.headers);
  }
}

void main() {
  final server = _Huge();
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

  Map<String, Object?> log(String id, String name, Map<String, Object?> v) => {
        'id': id,
        'user_id': memberA,
        'food_name': name,
        'meal_type': 'lunch',
        'logged_at': DateTime.now().toUtc().toIso8601String(),
        ...v,
      };

  final bad = log('n1', 'Oats', {
    'calories': 'NaN',
    'protein': 'Infinity',
    'carbs': _huge,
    'fat': 10,
  });
  final good = log('n2', 'Rice', {
    'calories': 400,
    'protein': 30,
    'carbs': 50,
    'fat': 5,
  });

  void seed(List<Map<String, Object?>> logs) {
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {memberA: logs},
      'client_nutrition_plans': {
        memberA: [
          {
            'calories_target': 2000,
            'protein_g': 120,
            'carbs_g': 200,
            'fat_g': 60,
          }
        ],
      },
    });
  }

  List<String> records() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') '${f.error}',
      ]..sort();

  group("today's totals (Nutrition, Meals, Activity)", () {
    test('premise: 1e400 reaches the app as Infinity', () async {
      seed([
        log('n9', 'X', {'calories': _huge})
      ]);
      final rows = await NutritionService().getTodayLogs();
      expect(rows.single['calories'], double.infinity);
    });

    test('THE defect: one unreadable row failed the whole day', () async {
      seed([bad, good]);
      final totals = await NutritionService().getTodayTotals();
      expect(totals,
          {'calories': 400.0, 'protein': 30.0, 'carbs': 50.0, 'fat': 15.0},
          reason: 'an unreadable value counts as 0, as a missing one');
      expect(records(), [
        'Bad state: nutrition_logs.calories n1 is not a finite number: NaN',
        'Bad state: nutrition_logs.carbs n1 is not a finite number: Infinity',
        'Bad state: nutrition_logs.protein n1 is not a finite number: '
            'Infinity',
      ]);
    });

    test('THE defect: a 1e400 made the total Infinity (Activity threw)',
        () async {
      seed([
        log('n3', 'Big', {
          'calories': _huge,
          'protein': 0,
          'carbs': 0,
          'fat': 0,
        }),
        good,
      ]);
      final totals = await NutritionService().getTodayTotals();
      expect(totals['calories'], 400.0,
          reason: "THE defect: Infinity, and Activity's .round() threw");
      expect(totals.values.every((v) => v.isFinite), isTrue);
      expect(records(), [
        'Bad state: nutrition_logs.calories n3 is not a finite number: '
            'Infinity',
      ]);
    });

    test('control: readable rows add up exactly as before', () async {
      seed([
        good,
        log('n4', 'Egg',
            {'calories': 78.5, 'protein': 6, 'carbs': null, 'fat': 5}),
      ]);
      final totals = await NutritionService().getTodayTotals();
      expect(totals['calories'], 478.5);
      expect(totals['protein'], 36.0);
      expect(totals['carbs'], 50.0, reason: 'null is 0, as before');
      expect(records(), isEmpty);
    });
  });

  group("Nutrition: today's card and meal rows", () {
    Future<void> settle(WidgetTester t, [int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> mount(WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(900, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: NutritionScreen())));
      await settle(t);
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 12));
    }

    testWidgets('an unreadable meal reads 0, and the day is still shown',
        (t) async {
      seed([bad, good]);
      await mount(t);
      expect(t.takeException(), isNull,
          reason: "THE defect: the meal's row threw building");
      expect(find.textContaining("Couldn't"), findsNothing,
          reason: "THE defect: today's totals failed to load");
      expect(find.text('400 / 2000 kcal'), findsOneWidget,
          reason: 'the readable meal is the day');
      expect(find.text('0 kcal'), findsOneWidget,
          reason: "the unreadable meal's figure, as a missing one");
      expect(find.text('P: 0g'), findsOneWidget);
      expect(find.text('400 kcal'), findsOneWidget, reason: 'control');
      expect(find.text('P: 30g'), findsOneWidget, reason: 'control');
      expect(find.textContaining('NaN'), findsNothing);
      expect(find.textContaining('Infinity'), findsNothing);
      await close(t);
    });
  });

  group('Meals: a meal row (MealRowTile)', () {
    Future<void> pumpRow(WidgetTester t, Object? calories) async {
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: MealRowTile(meal: {
        'id': 'm1',
        'food_name': 'Oats',
        'meal_type': 'breakfast',
        'logged_at': null,
        'calories': calories,
      }))));
    }

    for (final (name, v) in <(String, Object?)>[
      ('"NaN"', 'NaN'),
      ('"Infinity"', 'Infinity'),
      ('1e400 (decoded as Infinity)', double.infinity),
    ]) {
      testWidgets('calories $name read 0, as none', (t) async {
        await pumpRow(t, v);
        expect(t.takeException(), isNull,
            reason: 'THE defect: the row threw building');
        expect(find.text('0'), findsOneWidget,
            reason: 'the figure for a meal with no calories');
        final semantics = t.ensureSemantics();
        await t.pump();
        await t.pump();
        expect(find.bySemanticsLabel('Oats Breakfast 0 kcal'), findsOneWidget);
        semantics.dispose();
        expect(records(), hasLength(greaterThanOrEqualTo(1)));
        expect(records().every((r) => r.contains('nutrition_logs.calories m1')),
            isTrue,
            reason: 'recorded with its row');
      });
    }

    testWidgets('control: a readable value reads as before', (t) async {
      await pumpRow(t, 380.4);
      expect(find.text('380'), findsOneWidget);
      final semantics = t.ensureSemantics();
      await t.pump();
      expect(find.bySemanticsLabel('Oats Breakfast 380 kcal'), findsOneWidget);
      semantics.dispose();
      await pumpRow(t, null);
      expect(find.text('0'), findsOneWidget, reason: 'none, as before');
      expect(reported, isEmpty);
    });
  });
}
