// M15 · the add-meal sheet logs what the member chose, in the numbers typed.
//
//  * A barcode scan returns its values PER 100 g (`lookupBarcode`), and a whole
//    product was logged on the scan itself as "1 serving" of them: no amount
//    asked, a 100 g figure recorded as whatever a serving is. It is now picked
//    like a search result (100 g a serving), and logged by the Log button, at
//    the servings chosen.
//  * Add Custom Food read its numbers with `double.tryParse`: "1,200", "-5" or
//    "abc" were saved as 0 (or a negative), and "12,5" — a comma decimal — as
//    0. Text that is not a number is now said and not saved; a comma decimal is
//    read. A blank field is still 0 (barcode_missing_values_test pins that).
//
// HOW TO SEE IT FAIL: copy the pre-M15 meals_dashboard_screen.dart in: every
// test here fails but the POSITIVE CONTROL.
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/barcode_scan_view.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

/// No food database here: nothing is looked up online.
class _NoOff implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async =>
      ResponseBody.fromString('{}', 200, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
  @override
  void close({bool force = false}) {}
}

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const scanner = 'dev.steenbakker.mobile_scanner/scanner';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('$scanner/method'),
        (call) async => switch (call.method) {
              'state' => 2, // denied: the view says so and stays up
              'request' => false,
              _ => null,
            });
    for (final name in ['event', 'deviceOrientation']) {
      messenger.setMockMethodCallHandler(
          MethodChannel('$scanner/$name'), (call) async => null);
    }
    await initTwoMemberSupabase(server);
    NutritionService.openFoodFacts.httpClientAdapter = _NoOff();
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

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

  var logged = 0;
  Future<void> open(WidgetTester t, {String mode = 'barcode'}) async {
    logged = 0;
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
                builder: (_) => AddMealSheet(
                    initialMode: mode, onLogged: () => logged++),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await settle(t);
  }

  Future<void> scan(WidgetTester t, Map<String, Object?> food) async {
    t.widget<BarcodeScanView>(find.byType(BarcodeScanView)).onFound(food);
    await settle(t);
  }

  Iterable<SeenRequest> meals() => server.writes('nutrition_logs');

  Finder field(String hint) =>
      find.ancestor(of: find.text(hint), matching: find.byType(TextField));

  group('barcode: a whole product is per 100 g', () {
    testWidgets('picked, not logged, on the scan; logged by Log as 100 g x the '
        'servings chosen', (t) async {
      await open(t);
      await scan(t, {
        'name': 'Oats', 'calories': 380.0, 'protein': 13.0, 'carbs': 60.0,
        'fat': 7.5,
      });
      expect(meals(), isEmpty,
          reason: 'THE defect: logged on the scan as "1 serving" of a 100 g '
              'figure: ${meals().toList()}');
      expect(logged, 0);
      expect(find.text('Food Added!'), findsNothing);
      // The same picked-food view a search result opens.
      expect(find.text('Servings (100g)'), findsOneWidget);
      expect(find.text('Log Oats'), findsOneWidget);
      t.widget<Slider>(find.byType(Slider)).onChanged!(2.0);
      await settle(t);
      expect(meals(), isEmpty);
      await t.tap(find.text('Log Oats'));
      await settle(t);
      final meal = meals().single;
      expect(
          (meal.who, meal.row['food_name'], meal.row['calories'],
              meal.row['protein'], meal.row['carbs'], meal.row['fat']),
          (memberA, 'Oats', 760, 26, 120, 15));
      expect((meal.row['amount_g'], meal.row['serving_unit']), (200, 'g'),
          reason: 'per 100 g, so 2 servings are 200 g — not "1 serving"');
      expect(logged, 1);
      expect(reported, isEmpty);
      await close(t);
    });

    testWidgets('one serving, untouched, is 100 g', (t) async {
      await open(t);
      await scan(t, {
        'name': 'Cola Zero', 'calories': 0, 'protein': 0, 'carbs': 0, 'fat': 0,
      });
      expect(meals(), isEmpty);
      await t.tap(find.text('Log Cola Zero'));
      await settle(t);
      final row = meals().single.row;
      expect(
          (row['calories'], row['fat'], row['amount_g'], row['serving_unit']),
          (0, 0, 100, 'g'));
      await close(t);
    });
  });

  group('Add Custom Food: what is typed is what is saved, or it is said', () {
    Future<void> openNew(WidgetTester t) async {
      await open(t, mode: 'manual');
      await t.enterText(find.byType(TextField), 'z'); // matches no food
      await settle(t);
      await t.tap(find.textContaining('manually'));
      await settle(t);
      await t.enterText(field('Food name'), 'Granola');
      await t.enterText(field('Calories'), '250');
      expect(find.text('Add Custom Food'), findsOneWidget, reason: 'premise');
    }

    /// A new food is listed, last, to be picked.
    Future<void> pickNew(WidgetTester t) async {
      await t.scrollUntilVisible(find.text('Granola'), 200,
          scrollable: find
              .descendant(
                  of: find.byType(AddMealSheet),
                  matching: find.byType(Scrollable))
              .last);
      await t.tap(find.text('Granola'));
      await settle(t);
    }

    for (final (hint, what, text) in [
      ('Calories', 'calories', '1,200'),
      ('Protein (g)', 'protein', 'abc'),
      ('Carbs (g)', 'carbs', '12,'),
      ('Fat (g)', 'fat', '-5'),
    ]) {
      testWidgets('$hint "$text": said, the sheet stays, nothing saved; then '
          'a number is taken', (t) async {
        await openNew(t);
        await t.enterText(field(hint), text);
        await t.tap(find.text('Add to List'));
        await settle(t);
        expect(find.text('Add Custom Food'), findsOneWidget,
            reason: 'THE defect: "$text" was saved (as 0 or as typed)');
        final said = find.text(numberInputProblem(text, what: what)!);
        expect(said, findsOneWidget);
        expect(said.hitTestable(), findsOneWidget);
        expect(server.writes(), isEmpty);
        await t.enterText(
            find.ancestor(of: find.text(text), matching: find.byType(TextField)),
            '12');
        await t.tap(find.text('Add to List'));
        await settle(t);
        expect(find.text('Add Custom Food'), findsNothing);
        await pickNew(t);
        await t.tap(find.text('Log Granola'));
        await settle(t);
        final row = meals().single.row;
        expect(row[what], 12);
        await close(t);
      });
    }

    testWidgets('Protein "12,5" is saved as 12.5', (t) async {
      await openNew(t);
      await t.enterText(field('Protein (g)'), '12,5');
      await t.tap(find.text('Add to List'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsNothing,
          reason: 'a comma decimal is a number');
      await pickNew(t);
      await t.tap(find.text('Log Granola'));
      await settle(t);
      final row = meals().single.row;
      expect((row['calories'], row['protein'], row['amount_g']),
          (250, 12.5, 100),
          reason: 'THE defect: "12,5" was saved as 0');
      await close(t);
    });

    testWidgets('a scanned product completed with "1,5" g of fat: 1.5',
        (t) async {
      await open(t);
      await scan(t, {
        'name': 'Granola', 'calories': 250.0, 'protein': 5.0, 'carbs': 40.0,
        'fat': null,
      });
      await t.tap(find.text('Add manually'));
      await settle(t);
      await t.enterText(field('Fat (g)'), '1,5');
      await t.tap(find.text('Add to List'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsNothing,
          reason: 'a comma decimal is a number, not a value to ask for');
      await t.tap(find.text('Log Granola'));
      await settle(t);
      expect(meals().single.row['fat'], 1.5);
      await close(t);
    });

    testWidgets('every number field has a decimal key', (t) async {
      await openNew(t);
      for (final hint in [
        'Calories', 'Serving (g)', 'Protein (g)', 'Carbs (g)', 'Fat (g)',
      ]) {
        expect(t.widget<TextField>(field(hint)).keyboardType, decimalKeyboard,
            reason: hint);
      }
      await close(t);
    });

    testWidgets('POSITIVE CONTROL (old too): plain numbers, and a blank is 0',
        (t) async {
      await openNew(t);
      await t.enterText(field('Protein (g)'), '7.25');
      await t.tap(find.text('Add to List'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsNothing);
      await pickNew(t);
      await t.tap(find.text('Log Granola'));
      await settle(t);
      final row = meals().single.row;
      expect((row['calories'], row['protein'], row['carbs'], row['fat']),
          (250, 7.25, 0, 0));
      await close(t);
    });
  });
}
