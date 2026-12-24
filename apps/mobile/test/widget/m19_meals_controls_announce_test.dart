import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/domain/meal_row.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// M19 · NP-11 (rest). Meals' choice and action controls were bare
// GestureDetectors over text: the day-strip date chips (the chosen day shown
// by colour only), the Add Meal sheet's meal-type chips (colour only),
// "+ Log a meal" on an empty tab and "Add to List" in Add Custom Food. A
// screen-reader user heard the words with no button role and no selected
// state. The house wrapper adds roles and state, no new words.
//
// HOW TO SEE IT FAIL: restore meals_dashboard_screen.dart from
// cplus-run/mission19/before_copies/a11y/.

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

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec'
];
String _dayLabel(DateTime d) => '${_months[d.month - 1]} ${d.day}';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const scanner = 'dev.steenbakker.mobile_scanner/scanner';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('$scanner/method'),
        (call) async => switch (call.method) {
              'state' => 2,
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
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'id': memberA, 'role': 'client', 'first_name': 'F', 'last_name': 'L'}
        ],
      },
      'nutrition_logs': {memberA: []},
      'client_nutrition_plans': {
        memberA: [
          {
            'calories_target': 2000,
            'protein_g': 120,
            'carbs_g': 200,
            'fat_g': 60
          }
        ],
      },
    });
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 10]) async {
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

  SemanticsData of(WidgetTester t, Finder f) =>
      t.getSemantics(f).getSemanticsData();

  group('the Meals screen', () {
    Future<void> mount(WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(900, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(const ProviderScope(
          child: MaterialApp(home: MealsDashboardScreen())));
      await settle(t);
    }

    testWidgets('the date chips are buttons and say which day is shown',
        (t) async {
      final h = t.ensureSemantics();
      await mount(t);
      final today = DateTime.now();
      final yesterday = DateTime(today.year, today.month, today.day - 1);
      final chosen = of(t, find.text(_dayLabel(today)).last);
      expect(chosen.flagsCollection.isButton, isTrue,
          reason: 'THE defect: a date chip read as plain text');
      expect(chosen.flagsCollection.isSelected, Tristate.isTrue,
          reason: 'THE defect: the day shown was marked by colour only');
      final other = of(t, find.text(_dayLabel(yesterday)).last);
      expect(other.flagsCollection.isButton, isTrue);
      expect(other.flagsCollection.isSelected, Tristate.isFalse);
      await close(t);
      h.dispose();
    });

    testWidgets('"+ Log a meal" on an empty tab is a button', (t) async {
      final h = t.ensureSemantics();
      await mount(t);
      final add = find.text('+ Log a meal');
      expect(add, findsOneWidget, reason: 'premise: an empty tab');
      expect(of(t, add).flagsCollection.isButton, isTrue,
          reason: 'THE defect: read as plain text');
      await close(t);
      h.dispose();
    });

    testWidgets('control: a date chip still picks its day', (t) async {
      await mount(t);
      final today = DateTime.now();
      final yesterday = DateTime(today.year, today.month, today.day - 1);
      await t.tap(find.text(_dayLabel(yesterday)).last);
      await settle(t, 3);
      final style = t.widget<Text>(find.text(_dayLabel(yesterday)).last).style;
      expect(style?.fontWeight, FontWeight.w700, reason: 'now the chosen day');
      await close(t);
    });
  });

  group('the Add Meal sheet', () {
    Future<void> open(WidgetTester t, {String mode = 'manual'}) async {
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
                      AddMealSheet(initialMode: mode, onLogged: () {}),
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

    Finder inSheet(String text) => find.descendant(
        of: find.byType(AddMealSheet), matching: find.text(text));

    testWidgets('the meal-type chips are buttons; exactly one says chosen',
        (t) async {
      final h = t.ensureSemantics();
      await open(t);
      final chips = [
        for (final m in ['breakfast', 'lunch', 'dinner', 'snack'])
          of(t, inSheet(mealTypeLabel(m)!).first)
      ];
      for (final c in chips) {
        expect(c.flagsCollection.isButton, isTrue,
            reason: 'THE defect: a meal-type chip read as plain text');
        expect(c.flagsCollection.isSelected, isNot(Tristate.none),
            reason: 'THE defect: the chosen type was shown by colour only');
      }
      expect(
          chips.where((c) => c.flagsCollection.isSelected == Tristate.isTrue),
          hasLength(1));
      await close(t);
      h.dispose();
    });

    testWidgets('"Add to List" in Add Custom Food is a button', (t) async {
      final h = t.ensureSemantics();
      await open(t);
      await t.enterText(find.byType(TextField), 'z'); // matches no food
      await settle(t);
      await t.tap(find.textContaining('manually'));
      await settle(t);
      expect(find.text('Add Custom Food'), findsOneWidget, reason: 'premise');
      expect(of(t, find.text('Add to List')).flagsCollection.isButton, isTrue,
          reason: 'THE defect: read as plain text');
      await close(t);
      h.dispose();
    });
  });
}
