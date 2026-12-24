// Mission 19 device run · D6 (Meals) and D7 (Meals at the largest system
// font) on the emulator.
//
//   D6  NP-11: the day-strip date chips, "+ Log a meal", the Add Meal sheet's
//       meal-type chips and Add Custom Food's "Add to List" are buttons; the
//       chosen day and meal type are selected. The driver saves the Android
//       accessibility tree (`uiautomator dump`), which is what TalkBack reads.
//   D7  the same at the system font size 2.0: no overflow; screenshots.
//
// No backend: a signed-in fake member on an unroutable address
// (test/support/member_switch_server.dart) with an empty day; the food search
// answers nothing (a local adapter, as the host test). Driven by
// cplus-run/mission19/device/drive.sh.

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/domain/meal_row.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/member_switch_server.dart';
import 'm19_device_support.dart';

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
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final server = MemberSwitchServer();

  setUpAll(() async {
    await initTwoMemberSupabase(server);
    NutritionService.openFoodFacts.httpClientAdapter = _NoOff();
    await signInAs(memberA);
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

  Finder inSheet(String text) =>
      find.descendant(of: find.byType(AddMealSheet), matching: find.text(text));

  Future<void> run(WidgetTester t, String p) async {
    final today = DateTime.now();
    final yesterday = DateTime(today.year, today.month, today.day - 1);

    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            theme: TwelveCircleTheme.theme,
            home: const MealsDashboardScreen())));
    await realFonts(t);
    await waitFor(t, () => shown('+ Log a meal'),
        timeout: const Duration(seconds: 30));
    semantics(t, '$p chip today ${_dayLabel(today)} (chosen)',
        find.text(_dayLabel(today)).last);
    semantics(t, '$p chip yesterday ${_dayLabel(yesterday)}',
        find.text(_dayLabel(yesterday)).last);
    semantics(t, '$p + Log a meal', find.text('+ Log a meal'));
    await ready(t, '${p}_meals_dashboard');

    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        theme: TwelveCircleTheme.theme,
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(
              child: TextButton(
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
      ),
    ));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('open'));
    await waitFor(
        t, () => inSheet(mealTypeLabel('lunch')!).evaluate().isNotEmpty,
        timeout: const Duration(seconds: 20));
    await t.pump(const Duration(milliseconds: 800));
    for (final m in ['breakfast', 'lunch', 'dinner', 'snack']) {
      semantics(t, '$p meal-type ${mealTypeLabel(m)}',
          inSheet(mealTypeLabel(m)!).first);
    }
    await ready(t, '${p}_add_meal_sheet');

    await t.enterText(find.byType(TextField).first, 'z');
    await waitFor(
        t, () => find.textContaining('manually').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 20));
    await t.tap(find.textContaining('manually').first);
    await waitFor(t, () => shown('Add to List'),
        timeout: const Duration(seconds: 20));
    await t.pump(const Duration(milliseconds: 800));
    semantics(t, '$p Add to List', find.text('Add to List'));
    await ready(t, '${p}_add_custom_food');
  }

  testWidgets('D6: Meals controls on the device', (t) async {
    final overflows = watchOverflows('d6_meals');
    final h = t.ensureSemantics();
    await run(t, 'd6');
    mark('STATE d6_meals overflows=${overflows.length}');
    h.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
  });

  testWidgets('D7: Meals at the largest system font', (t) async {
    final overflows = watchOverflows('d7_meals');
    final h = t.ensureSemantics();
    try {
      await systemFontScale(t, 2.0);
      await run(t, 'd7');
      mark('STATE d7_meals overflows=${overflows.length}');
    } finally {
      await systemFontScale(t, 1.0);
      h.dispose();
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 2));
    }
  });
}
