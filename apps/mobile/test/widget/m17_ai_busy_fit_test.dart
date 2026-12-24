import 'dart:async';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/widgets/named_icon_button.dart';
import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_nutrition_provider.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_text.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/ai_nutrition_screen.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/grocery_list_screen.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/meal_plan_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-47 · the three AI nutrition screens while a request is out.
//
// UX-30 and UX-46 measured these screens idle and done, not busy. A fit-matrix
// sweep with the request held (cplus-run/mission17/ux47/probe_ai_busy_v1.log)
// found each one's "working" line in a Row that could not wrap:
//  * AI Meal Planner: the button's spinner and "Generating your meal plan..."
//    (meal_plan_screen.dart:194) — from 1x on every phone in the test font;
//  * Grocery List: the button's spinner and "Generating..."
//    (grocery_list_screen.dart:111) — from 1x on 320 dp, 1.3x on 360–390 dp,
//    2x everywhere;
//  * AI Nutrition Coach: the "Thinking..." bubble beside the coach's avatar
//    (ai_nutrition_screen.dart:326) — from 1.3x on 320 dp, 2x everywhere.
// Each label now wraps beside its spinner; the chat's bubble keeps its own
// width (the size of what it says) up to the line's. Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST; the service's
// one request held open (a Completer) and released after the measure; the
// grocery list given a meal plan (the notifier's own ready state). MOCKED.
// HOW TO SEE IT FAIL: the three screens from
// cplus-run/mission17/before_copies/ux47/ (failfirst/m17_ux47_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000ux047';

/// Every request this service makes waits until [gate] completes.
class _Held extends AiNutritionService {
  final gate = Completer<String>();
  @override
  Future<String> sendMessage({
    required String message,
    required List<Map<String, dynamic>> history,
    File? imageFile,
  }) =>
      gate.future;
}

class _Plan extends MealPlanNotifier {
  _Plan(super.s) {
    state = const AiText.ready('Mon: oats');
  }
}

enum _Screen { chat, plan, grocery }

const _busy = {
  _Screen.chat: 'Thinking...',
  _Screen.plan: 'Generating your meal plan...',
  _Screen.grocery: 'Generating...',
};

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugin.csdcorp.com/speech_to_text'),
            (call) async => false);
  });
  setUp(() => setFailureSink((_) {}));
  tearDown(resetFailureSink);

  Future<void> pumps(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Opens [which], starts its request and leaves it out. Overflow recording
  /// starts at [startRecording], just before the request.
  Future<_Held> busy(WidgetTester t, _Screen which,
      {void Function()? startRecording}) async {
    final svc = _Held();
    final router = GoRouter(routes: [
      GoRoute(
          path: '/',
          builder: (_, __) => switch (which) {
                _Screen.chat => const AiNutritionScreen(),
                _Screen.plan => const MealPlanScreen(),
                _Screen.grocery => const GroceryListScreen(),
              }),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      aiNutritionServiceProvider.overrideWithValue(svc),
      nutritionGoalsProvider.overrideWith((ref) async =>
          {'calories': 2600, 'protein': 190, 'carbs': 300, 'fat': 90}),
      if (which == _Screen.grocery)
        mealPlanNotifierProvider.overrideWith((ref) => _Plan(svc)),
    ], child: MaterialApp.router(routerConfig: router)));
    await pumps(t);
    startRecording?.call();
    switch (which) {
      case _Screen.chat:
        await t.enterText(find.byType(TextField), 'What should I eat today?');
        await t.tap(find.byWidgetPredicate(
            (w) => w is NamedIconButton && w.label == 'Send'));
      case _Screen.plan:
        await t.ensureVisible(find.text('Generate Meal Plan'));
        await t.pump();
        await t.tap(find.text('Generate Meal Plan'));
      case _Screen.grocery:
        await t.tap(find.text('Generate Grocery List'));
    }
    await pumps(t);
    return svc;
  }

  Future<void> close(WidgetTester t, _Held svc) async {
    svc.gate.complete('');
    await pumps(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  for (final which in _Screen.values) {
    group(which.name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: "${_busy[which]}" fits, nothing shrunk',
              (t) async {
            var seen = <String>[];
            // Tall enough that the chat's lazy list builds the busy row
            // below the greeting at 3x on 320 dp.
            fitWindow(t, w, h * 8, s);
            final svc = await busy(t, which,
                startRecording: () => seen = recordOverflows());
            expect(find.text(_busy[which]!), findsOneWidget,
                reason: 'premise: the request is out');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: the busy line overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(Router<Object>));
            await close(t, svc);
          });
        }
      }
    });
  }

  // Controls at 1x on a wide phone: as before.
  for (final which in [_Screen.plan, _Screen.grocery]) {
    testWidgets(
        'control (${which.name}, 860 dp, 1x): spinner and label on one line, '
        'centred in the button', (t) async {
      fitWindow(t, 860, 844 * 2, 1.0);
      final svc = await busy(t, which);
      final label = find.text(_busy[which]!);
      expectWholeOnOneLine(t, label);
      final spin = t.getRect(find.byType(CircularProgressIndicator));
      final text = t.getRect(label);
      final button = t.getRect(
          find.ancestor(of: label, matching: find.byType(ElevatedButton)));
      expect((spin.center.dy - text.center.dy).abs(), lessThan(4));
      expect(text.left - spin.right, closeTo(12, 0.5));
      final mid = (spin.left + text.right) / 2;
      expect((mid - button.center.dx).abs(), lessThan(2),
          reason: 'the pair is centred in the button, as before');
      await close(t, svc);
    });
  }

  testWidgets(
      'control (chat, 860 dp, 1x): "Thinking..." on one line in a bubble the '
      'size of what it says, beside the avatar', (t) async {
    fitWindow(t, 860, 844 * 2, 1.0);
    final svc = await busy(t, _Screen.chat);
    final label = find.text('Thinking...');
    expectWholeOnOneLine(t, label);
    final text = t.getRect(label);
    final spin = t.getRect(find.byType(CircularProgressIndicator));
    final bubble = t.getRect(
        find.ancestor(of: label, matching: find.byType(Container)).first);
    expect((spin.center.dy - text.center.dy).abs(), lessThan(4));
    expect(text.left - spin.right, closeTo(8, 0.5));
    // The bubble's padding is 14 a side: it is as wide as its content, not the
    // line.
    expect(bubble.right - text.right, closeTo(14, 1));
    expect(bubble.left, lessThan(80), reason: 'beside the avatar');
    await close(t, svc);
  });
}
