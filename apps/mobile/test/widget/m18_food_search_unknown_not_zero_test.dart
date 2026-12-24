import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/models/food_model.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 18 · CL-1 (completeness sweep, P2): food SEARCH logged a nutrient
// the food database does not give as 0.
//
// The barcode and AI-scan paths keep a value not given as unknown (P0-FL-61:
// "a value not given is null, never 0") and send the product to the
// completion sheet. Search built its Food with 0 for a missing protein, carbs
// or fat — online (`searchFoodsOnline`) and from the cache, which the barcode
// path now fills with nulls on purpose (`searchFoodsCached`) — and a quick
// add wrote that 0 into nutrition_logs. A nutrient given as text ("unknown",
// as the barcode tests' own fixture) made `as num?` throw, and the whole
// search failed. Now an unknown value stays unknown (NaN, as the barcode
// path's completion data), is shown as "—", and picking or quick-adding such
// a result opens the same "Add Custom Food" completion sheet, with what is
// known filled in.
//
// Harness: the real AddMealSheet and NutritionService; OpenFoodFacts and
// PostgREST faked. MOCKED.
// HOW TO SEE IT FAIL: nutrition_service.dart and meals_dashboard_screen.dart
// from cplus-run/mission18/before_copies/cl1/ (failfirst/m18_cl1_prefix.log).

class _Off implements HttpClientAdapter {
  Object answer = const {};
  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async =>
      ResponseBody.fromString(jsonEncode(answer), 200, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
  @override
  void close({bool force = false}) {}
}

Map<String, Object?> _product(
        String code, String name, Map<String, Object?> nutriments) =>
    {'code': code, 'product_name': name, 'nutriments': nutriments};

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  final off = _Off();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    NutritionService.openFoodFacts.httpClientAdapter = off;
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  group('the search', () {
    Future<List<Food>> online() async {
      final found = await NutritionService().searchFoodsOnline('granola');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return found;
    }

    test('a macro the database does not give is unknown, not 0', () async {
      off.answer = {
        'products': [
          _product('1', 'Granola', {'energy-kcal_100g': 400, 'fat_100g': 9}),
        ],
      };
      final f = (await online()).single;
      expect((f.calories, f.fat), (400, 9));
      expect(f.protein.isNaN && f.carbs.isNaN, isTrue,
          reason: 'THE defect: protein ${f.protein}, carbs ${f.carbs} '
              '(not given) were 0');
    });

    test(
        'a nutrient given as text is unknown, and the other products are '
        'still found', () async {
      off.answer = {
        'products': [
          _product(
              '1', 'Granola', {'energy-kcal_100g': 400, 'fat_100g': 'unknown'}),
          _product('2', 'Oats', {
            'energy-kcal_100g': 380,
            'proteins_100g': 13,
            'carbohydrates_100g': 60,
            'fat_100g': 7,
          }),
        ],
      };
      final found = await online();
      expect(found.map((f) => f.name), ['Granola', 'Oats'],
          reason: 'THE defect: one text value failed the whole search');
      expect(found.first.fat.isNaN, isTrue);
      expect(
          (found.last.protein, found.last.carbs, found.last.fat), (13, 60, 7));
    });

    test('a cached food with a null macro is unknown, not 0', () async {
      server.rows['foods'] = {
        memberA: [
          {
            'barcode': '1',
            'name': 'Granola',
            'brand': 'B',
            'calories_per_100g': 400,
            'protein_per_100g': null,
            'carbs_per_100g': 60,
            'fat_per_100g': 9,
          }
        ],
      };
      final f = (await NutritionService().searchFoodsCached('granola')).single;
      expect(f.protein.isNaN, isTrue,
          reason: 'THE defect: the cached null came back as 0');
      expect((f.calories, f.carbs, f.fat), (400, 60, 9));
    });
  });

  group('the sheet', () {
    Future<void> settle(WidgetTester t, [int n = 8]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 12));
    }

    Future<void> search(WidgetTester t) async {
      off.answer = {
        'products': [
          _product('1', 'Zebra Granola', {'energy-kcal_100g': 400}),
          _product('2', 'Zebra Oats', {
            'energy-kcal_100g': 380,
            'proteins_100g': 13,
            'carbohydrates_100g': 60,
            'fat_100g': 7,
          }),
        ],
      };
      await t.binding.setSurfaceSize(const Size(500, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: ctx,
                  isScrollControlled: true,
                  builder: (_) =>
                      AddMealSheet(initialMode: 'manual', onLogged: () {}),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await t.tap(find.text('open'));
      await settle(t);
      await t.enterText(find.byType(TextField).first, 'zebra');
      await t.pump(const Duration(milliseconds: 400));
      await settle(t);
      expect(find.text('Zebra Granola'), findsOneWidget,
          reason: 'premise: the incomplete product is listed');
      expect(find.text('Zebra Oats'), findsOneWidget,
          reason: 'premise: the whole product is listed');
    }

    Finder quickAdd(String name) => find.descendant(
        of: find.ancestor(
            of: find.text(name),
            matching: find.byWidgetPredicate(
                (w) => w.runtimeType.toString() == '_FoodRow')),
        matching: find.byIcon(Icons.add));

    testWidgets('an incomplete result shows its unknown as "—", not 0',
        (t) async {
      await search(t);
      final row = find.ancestor(
          of: find.text('Zebra Granola'),
          matching: find.byWidgetPredicate(
              (w) => w.runtimeType.toString() == '_FoodRow'));
      expect(
          find.descendant(of: row, matching: find.text('P: —')), findsOneWidget,
          reason: 'THE defect: shown as "P: 0g"');
      await close(t);
    });

    testWidgets(
        'quick-adding an incomplete result logs nothing and opens the '
        'completion sheet', (t) async {
      await search(t);
      await t.tap(quickAdd('Zebra Granola'));
      await settle(t);
      expect(server.writes('nutrition_logs'), isEmpty,
          reason: 'THE defect: logged with 0 g protein, carbs and fat');
      expect(find.text('Add Custom Food'), findsOneWidget,
          reason: 'it is completed as a scanned product is');
      await close(t);
    });

    testWidgets('picking an incomplete result opens the completion sheet',
        (t) async {
      await search(t);
      await t.tap(find.text('Zebra Granola'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsOneWidget,
          reason: 'THE defect: its detail offered to log it with 0s');
      expect(server.writes('nutrition_logs'), isEmpty);
      await close(t);
    });

    // M18 · review_post PL-5: completing it left the "—" row and added the
    // completed food as a second row of the same name.
    // HOW TO SEE IT FAIL: failfirst/m18_post_pl5_prefix.log.
    testWidgets('a completed result replaces its incomplete row', (t) async {
      await search(t);
      await t.tap(find.text('Zebra Granola'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsOneWidget, reason: 'premise');
      await t.enterText(find.widgetWithText(TextField, 'Protein (g)'), '10');
      await t.enterText(find.widgetWithText(TextField, 'Carbs (g)'), '60');
      await t.enterText(find.widgetWithText(TextField, 'Fat (g)'), '9');
      await t.tap(find.text('Add to List'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsNothing, reason: 'premise');
      // Saved, it is picked (its detail, ready to log): back to the list.
      await t.tap(find.bySemanticsLabel('Back').last);
      await settle(t);
      final rows = find.ancestor(
          of: find.text('Zebra Granola'),
          matching: find.byWidgetPredicate(
              (w) => w.runtimeType.toString() == '_FoodRow'));
      expect(rows, findsOneWidget,
          reason: 'THE defect: the incomplete row stayed beside the completed '
              'one');
      expect(
          find.descendant(of: rows, matching: find.text('P: —')), findsNothing,
          reason: 'the row left is the completed one');
      expect(find.text('Zebra Oats'), findsOneWidget,
          reason: 'the other results are kept (CN-4)');
      await close(t);
    });

    testWidgets('control: a whole result is still quick-added', (t) async {
      await search(t);
      await t.tap(quickAdd('Zebra Oats'));
      await settle(t);
      final meal = server.writes('nutrition_logs').single.body as Map;
      expect((meal['calories'], meal['protein'], meal['carbs'], meal['fat']),
          (380, 13, 60, 7));
      await close(t);
    });
  });
}
