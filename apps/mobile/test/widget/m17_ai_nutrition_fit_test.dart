import 'package:circle_fitness/features/ai_nutrition/presentation/ai_nutrition_screen.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/meal_plan_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-30 · the AI Nutrition Coach and the AI Meal Planner at
// large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/nufit/probe_prefix.log):
//  * AI Nutrition Coach: the app bar's title — an icon, then "AI Nutrition
//    Coach" over "Powered by Claude" — was a Row that could not shrink: it
//    overflowed on every phone at every scale in the test font (Flutter caps
//    an app bar title at 1.34x, so in a real font from about 1.3x on a 320 dp
//    phone, between the back button and the menu).
//  * AI Meal Planner: each target slider's label and value ("Calories",
//    "2600 kcal") could not wrap (from 1.3x on 320–360 dp, 2x everywhere).
// The title now takes the room between the two buttons and each line ends in
// "…" when it does not fit (an app bar has one line's height: the chat's
// name follows OD-M17-17 item 14). The slider rows use SpreadWrap (UX-21).
// Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST; nutrition
// goals overridden; speech-to-text answered as
// ai_nutrition_failures_and_identity_test does. MOCKED.
// HOW TO SEE IT FAIL: ai_nutrition_screen.dart and meal_plan_screen.dart from
// cplus-run/mission17/before_copies/ux30/ (failfirst/m17_ux30_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4556';

/// Mission 18 · R4-F3: screens with no horizontal list in their source (so
/// expectStripTextNotClipped has nothing to measure on them). Checked by
/// grepping each screen's file for `Axis.horizontal`: none.
const _noStrip = {'AI Meal Planner'};

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugin.csdcorp.com/speech_to_text'),
            (call) async => false);
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      nutritionGoalsProvider.overrideWith((ref) async =>
          {'calories': 2600, 'protein': 190, 'carbs': 300, 'fat': 90}),
    ], child: MaterialApp.router(routerConfig: router)));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'AI Nutrition Coach': (() => const AiNutritionScreen(), 'Plan my week'),
    'AI Meal Planner': (() => const MealPlanScreen(), 'Set Your Targets'),
  };

  for (final MapEntry(key: name, value: (screen, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-48: and no chip's words cut off by its strip.
            expectStripTextNotClipped(t, find.byType(Router<Object>),
                noStripReason: _noStrip.contains(name)
                    ? 'no horizontal list on this screen'
                    : null);
            // M17 · UX-50: nor any text's, anywhere on the screen.
            expectNoTextClipped(t, find.byType(Router<Object>));
            await close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets(
        'control at ${s}x (860 dp): the coach\'s title and subtitle whole, '
        'beside its icon', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const AiNutritionScreen());
      for (final text in ['AI Nutrition Coach', 'Powered by Claude']) {
        expectWholeOnOneLine(t, find.text(text));
      }
      final icon = t.getRect(find.byIcon(Icons.psychology).first);
      final title = t.getRect(find.text('AI Nutrition Coach'));
      expect(title.left, greaterThan(icon.right));
      expect(title.top, lessThan(icon.bottom));
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): each target\'s value on its label\'s line, '
        'at the right', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const MealPlanScreen());
      for (final (label, value) in [
        ('Calories', '2600 kcal'),
        ('Protein', '190 g'),
      ]) {
        final l = t.getRect(find.text(label));
        final v = t.getRect(find.text(value));
        expect(v.center.dy, closeTo(l.center.dy, 1), reason: value);
        expect(v.left, greaterThan(l.left + 400), reason: value);
      }
      await close(t);
    });
  }
}
