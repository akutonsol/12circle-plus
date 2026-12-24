import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/nutrition/data/models/food_model.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 26 · W4 · EA-I4-09 (TRIAGE_M26 §2; M25 · W6 fixed three of the
// class): four sliders had no `semanticFormatterCallback`, so a screen reader
// announced Slider's default, a percentage of the track, not the value the
// screen draws:
//  * Personal Info › Training Days / Week (personal_info_screen.dart:890,
//    1-7): 4 days was "50%"; the row draws `countLabel(days, 'day')`;
//  * Nutrition › Log Meal › Servings (nutrition_screen.dart:705, 0.5-5): one
//    serving was "11%"; the sheet draws `servings.toStringAsFixed(1)`;
//  * Meals › food › Servings (meals_dashboard_screen.dart:1765): the same;
//  * Intake › Lifestyle › Stress Level (intake_flow_screen.dart:6738, 0-10):
//    5 was "50%"; the slider's own label draws 'Not set' / '<n>/10'.
// Each now says the text its screen already draws for that value, and its
// next / previous values likewise. No new word: the servings figure stays a
// bare figure (a unit or name for it is the §F #24 owner question).
//
// MOCKED: support/row_checking_postgrest.dart (signed in; the intake profile
// read answers the Lifestyle page); Personal Info's profile is overridden as
// m17_personal_info_numbers_test does; the Meals sheet takes a stand-in
// service as m17_food_detail_fit_test does.
// HOW TO SEE IT FAIL: the four lib files from
// cplus-run/mission26/impl/W4/before/ (logs/EA09_before.log).

const _uid = '00000000-0000-4000-8000-0000000e0904';

class _Nutrition implements NutritionService {
  static final food = Food(
      id: 'f1',
      name: 'Greek Yogurt',
      brand: '',
      calories: 100,
      protein: 10,
      carbs: 4,
      fat: 0,
      fiber: 0,
      sugar: 4,
      servingSize: 170,
      servingUnit: 'g');

  @override
  List<Food> getSampleFoods() => [food];
  @override
  List<Food> searchFoods(String query) => [food];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The slider's own semantics node: the one its render object makes, not the
/// focus/mouse wrappers above it (m25_w6_ea09_slider_semantic_values_test).
SemanticsData _slider(WidgetTester t, [Finder? slider]) => t
    .getSemantics(find.descendant(
        of: slider ?? find.byType(Slider),
        matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')))
    .getSemanticsData();

/// Moves the slider to [v] as a drag would (its own onChanged).
Future<void> _setTo(WidgetTester t, double v) async {
  t.widget<Slider>(find.byType(Slider)).onChanged!(v);
  await t.pump();
}

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(server.reset);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  void bigView(WidgetTester t) {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  group('Personal Info › Training Days / Week', () {
    Future<void> open(WidgetTester t) async {
      bigView(t);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProfileProvider.overrideWith((ref) async => {
                'id': _uid,
                'first_name': 'Jordan',
                'last_name': 'Lee',
                'role': 'client',
                'training_days_per_week': 4,
              }),
        ],
        child: const MaterialApp(home: PersonalInfoScreen()),
      ));
      await settle(t);
    }

    testWidgets('THE defect: 4 says "4 days", as the row draws it', (t) async {
      final semantics = t.ensureSemantics();
      await open(t);
      expect(find.text('4 days'), findsOneWidget, reason: 'premise: drawn');
      final s = _slider(t);
      expect(s.value, '4 days', reason: 'EA-I4-09: announced as "50%"');
      expect(s.increasedValue, '5 days');
      expect(s.decreasedValue, '3 days');
      semantics.dispose();
      await close(t);
    });

    testWidgets('THE defect: the ends say "1 day" and "7 days"', (t) async {
      final semantics = t.ensureSemantics();
      await open(t);
      await _setTo(t, 1);
      expect(find.text('1 day'), findsOneWidget, reason: 'premise: drawn');
      expect(_slider(t).value, '1 day');
      expect(_slider(t).increasedValue, '2 days');
      await _setTo(t, 7);
      expect(find.text('7 days'), findsOneWidget, reason: 'premise: drawn');
      expect(_slider(t).value, '7 days');
      expect(_slider(t).decreasedValue, '6 days');
      semantics.dispose();
      await close(t);
    });
  });

  group('Nutrition › Log Meal › Servings', () {
    testWidgets(
        'THE defect: one serving says "1.0", as drawn; next "1.5", '
        'previous "0.5"; 2.5 says "2.5"', (t) async {
      final semantics = t.ensureSemantics();
      bigView(t);
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: NutritionScreen())));
      await settle(t);
      await t.tap(find.text('Log Meal').first);
      await settle(t);
      await t.tap(find.text('Chicken Breast'));
      await settle(t, 2);
      expect(find.text('1.0'), findsOneWidget, reason: 'premise: drawn');
      var s = _slider(t);
      expect(s.value, '1.0', reason: 'EA-I4-09: announced as "11%"');
      expect(s.increasedValue, '1.5');
      expect(s.decreasedValue, '0.5');
      await _setTo(t, 2.5);
      expect(find.text('2.5'), findsOneWidget, reason: 'premise: drawn');
      s = _slider(t);
      expect(s.value, '2.5');
      expect(s.increasedValue, '3.0');
      semantics.dispose();
      await close(t);
    });
  });

  group('Meals › food › Servings', () {
    testWidgets(
        'THE defect: one serving says "1.0", as drawn; the ends say "0.5" '
        'and "5.0"', (t) async {
      final semantics = t.ensureSemantics();
      bigView(t);
      await t.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: Scaffold(
              body: AddMealSheet(onLogged: () {}, service: _Nutrition())),
        ),
      ));
      await settle(t, 4);
      await t.tap(find.text('Greek Yogurt').first);
      await settle(t, 2);
      expect(find.text('1.0'), findsOneWidget, reason: 'premise: drawn');
      var s = _slider(t);
      expect(s.value, '1.0', reason: 'EA-I4-09: announced as "11%"');
      expect(s.increasedValue, '1.5');
      expect(s.decreasedValue, '0.5');
      await _setTo(t, 0.5);
      expect(find.text('0.5'), findsOneWidget, reason: 'premise: drawn');
      expect(_slider(t).value, '0.5');
      await _setTo(t, 5);
      expect(find.text('5.0'), findsOneWidget, reason: 'premise: drawn');
      s = _slider(t);
      expect(s.value, '5.0');
      expect(s.decreasedValue, '4.5');
      semantics.dispose();
      await close(t);
    });
  });

  group('Intake › Lifestyle › Stress Level', () {
    Future<void> open(WidgetTester t) async {
      server.reads['user_profiles'] = {
        'id': _uid,
        'onboarding_step': 16, // Lifestyle
        'onboarding_complete': false,
      };
      bigView(t);
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
      await settle(t);
      expect(find.text('STRESS LEVEL'), findsOneWidget, reason: 'premise');
    }

    testWidgets(
        'THE defect: unset says "Not set", as its label draws it; next '
        '"1/10"', (t) async {
      final semantics = t.ensureSemantics();
      await open(t);
      final slider = t.widget<Slider>(find.byType(Slider));
      expect(slider.label, 'Not set', reason: 'premise: its drawn label');
      final s = _slider(t);
      expect(s.value, 'Not set', reason: 'EA-I4-09: announced as "0%"');
      expect(s.increasedValue, '1/10');
      semantics.dispose();
      await close(t);
    });

    testWidgets(
        'THE defect: 5 says "5/10", as its label draws it; next "6/10", '
        'previous "4/10"; 10 says "10/10"', (t) async {
      final semantics = t.ensureSemantics();
      await open(t);
      await _setTo(t, 5);
      expect(t.widget<Slider>(find.byType(Slider)).label, '5/10',
          reason: 'premise: its drawn label');
      var s = _slider(t);
      expect(s.value, '5/10', reason: 'EA-I4-09: announced as "50%"');
      expect(s.increasedValue, '6/10');
      expect(s.decreasedValue, '4/10');
      await _setTo(t, 10);
      s = _slider(t);
      expect(s.value, '10/10');
      expect(s.decreasedValue, '9/10');
      semantics.dispose();
      await close(t);
    });
  });
}
