// E4 (scoring integrity, 2026-12-03): an award names the row it was earned
// by, so a server that checks the reference (PROV-SCORING-A's award_action)
// can find it.
//
// The shipped app sent `DateTime.now().microsecondsSinceEpoch` as a meal's
// reference (nutrition_service.dart) and the availability SLOT id as a
// booking's (booking_screen.dart) -- neither is a row the member owns, so a
// reference-checking server refuses both (42501) and Rule O records the
// refusal while the member silently earns nothing. Now the meal and the call
// are written under an id the app chose, and that id is the reference.
//
// What does NOT change today (award_points): every meal still has its own
// dedup key ('meal:<id>' instead of 'meal:<micros>'), and a booking is still
// keyed on its slot ('book:<slotId>'), so cancel + re-book of one slot still
// scores once.
//
// HOW TO SEE IT FAIL: put back 5df1f8c's nutrition_service.dart: the meal's
// reference is a timestamp and the insert names no row. The booking half is in
// booking_keeps_its_owner_test.dart; ScoreEngine.bookSession and newRowId are
// pinned in row_id_and_booking_key_test.dart.
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

Future<void> until(bool Function() done, String what) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 10)) fail('never: $what');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

final _v4 = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Map<String, dynamic> award(String action) => server
      .writes('award_points')
      .map((w) => w.row)
      .singleWhere((r) => r['p_action'] == action);

  test('a meal is written under an id, and its award names that row', () async {
    await NutritionService().logMeal(
        mealType: 'lunch', foodName: 'Rice', calories: 1, protein: 1,
        carbs: 1, fat: 1, servingSize: 1, servingUnit: 'g');
    await until(() => server.writes('award_points').isNotEmpty, 'the award');
    final meal = server.writes('nutrition_logs').single.row;
    expect(meal['id'], isA<String>(), reason: 'the insert names no row');
    expect(meal['id'] as String, matches(_v4));
    final a = award('meal_log');
    expect(a['p_ref_type'], 'meal');
    expect(a['p_ref_id'], meal['id'],
        reason: 'E4: the reference was a timestamp, not the meal');
    expect(a['p_dedup_key'], 'meal:${meal['id']}',
        reason: 'still one key per meal, as before');
    expect(reported, isEmpty);
  });

  test('two meals are two rows and two awards (no shared id)', () async {
    Future<void> log() => NutritionService().logMeal(
        mealType: 'lunch', foodName: 'Rice', calories: 1, protein: 1,
        carbs: 1, fat: 1, servingSize: 1, servingUnit: 'g');
    await log();
    await log();
    await until(
        () => server
                .writes('award_points')
                .where((w) => w.row['p_action'] == 'meal_log')
                .length ==
            2,
        'both awards');
    final ids = server.writes('nutrition_logs').map((w) => w.row['id']).toSet();
    expect(ids, hasLength(2));
    final refs = server
        .writes('award_points')
        .where((w) => w.row['p_action'] == 'meal_log')
        .map((w) => w.row['p_ref_id'])
        .toSet();
    expect(refs, ids);
  });

}
