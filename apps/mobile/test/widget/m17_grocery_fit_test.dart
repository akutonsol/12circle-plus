import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_nutrition_provider.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/ai_text.dart';
import 'package:circle_fitness/features/ai_nutrition/domain/grocery_list.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/grocery_list_screen.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/widgets/grocery_item_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-46 · the built Grocery List at large text and on narrow
// phones.
//
// Found by a fit-matrix sweep of the list once built (UX-43's sweep saw only
// the empty states; cplus-run/mission17/ux46/probe_grocery_v1.log): it
// overflowed on every phone at every size in the test font —
//  * the header, "Your Grocery List" and "Rebuild the list" in one Row with
//    spaceBetween (grocery_list_screen.dart:131) — from 1x on every phone;
//  * a category's name and its "0/2" count beside a Spacer
//    (grocery_item_card.dart:59) — a long name ("GRAINS & CARBS", one of the
//    five the app's own prompt asks for) from 1x on 320 dp, every name from 2x.
// Both are SpreadWraps (UX-21): the two ends of the line while they fit, the
// right-hand one under the left when they do not. Nothing is shrunk.
//
// Harness: the real screen and card; the meal plan and the list are the
// notifiers' own `ready` state (no request is made). MOCKED.
// HOW TO SEE IT FAIL: the two files from
// cplus-run/mission17/before_copies/ux46/ (failfirst/m17_ux46_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000ux046';

/// The shape the app asks for (ai_nutrition_service.dart, generateGroceryList).
const _list = '''PRODUCE:
- Spinach (2 bags)
- Sweet potatoes (3 lb)

PROTEINS:
- Chicken breast, boneless skinless (2 lb)

GRAINS & CARBS:
- Rolled oats (1 canister)

DAIRY & EGGS:
- Greek yogurt, plain (32 oz)
''';

class _Plan extends MealPlanNotifier {
  _Plan(super.s) {
    state = const AiText.ready('Mon: oats');
  }
}

class _Groceries extends GroceryListNotifier {
  _Groceries(super.s) {
    state = const AiText.ready(_list);
  }
}

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> open(WidgetTester t) async {
    final svc = AiNutritionService();
    await t.pumpWidget(ProviderScope(
      overrides: [
        mealPlanNotifierProvider.overrideWith((ref) => _Plan(svc)),
        groceryListNotifierProvider.overrideWith((ref) => _Groceries(svc)),
      ],
      child: const MaterialApp(home: GroceryListScreen()),
    ));
    await t.pump(const Duration(milliseconds: 100));
  }

  Future<void> close(WidgetTester t) => t.pumpWidget(const SizedBox());

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: the built list fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        // Tall enough that every category is built (the list is lazy).
        fitWindow(t, w, h * 6, s);
        await open(t);
        expect(find.text('Your Grocery List'), findsOneWidget,
            reason: 'premise');
        expect(find.text('GRAINS & CARBS'), findsOneWidget, reason: 'premise');
        expect(find.text('DAIRY & EGGS'), findsOneWidget, reason: 'premise');
        expect(overflowsIn(t, seen, find.byType(GroceryListScreen)), isEmpty,
            reason: 'THE defect: the header and the category rows overflowed');
        expectTextNotShrunk(t, find.byType(GroceryListScreen), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(GroceryListScreen));
        await close(t);
      });
    }
  }

  testWidgets('control at 1x (860 dp): the header and a category as before',
      (t) async {
    fitWindow(t, 860, 1400, 1.0);
    await open(t);
    final title = t.getRect(find.text('Your Grocery List'));
    final rebuild = t.getRect(find.text(groceryRebuildLabel));
    // One line: the title at the left, Rebuild at the right edge.
    expect((rebuild.center.dy - title.center.dy).abs(), lessThan(12));
    expect(title.left, lessThan(40));
    expect(860 - rebuild.right, lessThan(48),
        reason: 'Rebuild sits at the right edge, as with spaceBetween');

    final cardF = find.ancestor(
        of: find.text('GRAINS & CARBS'),
        matching: find.byType(GroceryItemCard));
    final card = t.getRect(cardF);
    final name = t.getRect(find.text('GRAINS & CARBS'));
    final count = t.getRect(
        find.descendant(of: cardF, matching: find.text(groceryProgress(0, 1))));
    expect((count.center.dy - name.center.dy).abs(), lessThan(8));
    expect(count.left, greaterThan(name.right));
    expect(card.right - count.right, lessThan(24),
        reason: 'the count at the card\'s right edge');
    await close(t);
  });

  testWidgets('control: a tick still counts at the right', (t) async {
    fitWindow(t, 390, 2400, 1.0);
    await open(t);
    final cardF = find.ancestor(
        of: find.text('PRODUCE'), matching: find.byType(GroceryItemCard));
    expect(
        find.descendant(of: cardF, matching: find.text('0/2')), findsOneWidget);
    await t.tap(find.text('Spinach (2 bags)'));
    await t.pump();
    expect(
        find.descendant(of: cardF, matching: find.text('1/2')), findsOneWidget);
    await close(t);
  });
}
