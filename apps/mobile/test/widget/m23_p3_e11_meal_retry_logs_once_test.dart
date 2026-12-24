import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';

// Mission 23 · P3 · E-11 · a lost response, then Retry, logged the meal twice.
//
// Every `logMeal` minted a new row id. When the insert landed but its answer
// was lost (the awards after it never throw), the sheet said "Could not log
// meal." and kept the food for one more tap (M17 CN-2) — and that tap stored a
// SECOND row. Members cannot delete a meal (OD-M15-15). Now the sheet's
// service keeps one attempt id for the meal being logged (the same food,
// servings and meal type) until it is logged; a retry sends the same id, and
// the primary key's 23505 for that id means the first try was stored: the
// awards go on for that row and nothing is thrown. The id is let go once the
// meal is logged, so logging the same food again is a new meal.
//
// Harness: the real NutritionService (and the meals dashboard's AddMealSheet
// with its own service) over a fake PostgREST (MemberSwitchServer) whose
// nutrition_logs keeps a primary key: a POST naming a stored id answers 409
// 23505 on nutrition_logs_pkey, as PostgREST does. A "lost" insert is stored
// and then the connection drops. MOCKED.
// HOW TO SEE IT FAIL: nutrition_service.dart as it was before this item
// (p3_impl/NU/logs/E-11_before.log): two rows.

class _Server extends MemberSwitchServer {
  /// The ids nutrition_logs holds, in the order stored.
  final stored = <String>[];

  /// The id each nutrition_logs POST named.
  final posted = <String>[];

  /// The next insert is stored, and its answer lost.
  bool loseNext = false;

  /// The unique constraint a duplicate is refused on.
  String constraint = 'nutrition_logs_pkey';

  @override
  void reset() {
    super.reset();
    stored.clear();
    posted.clear();
    loseNext = false;
    constraint = 'nutrition_logs_pkey';
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method != 'POST' ||
        !request.url.path.endsWith('/rest/v1/nutrition_logs')) {
      return super.send(request);
    }
    final body = jsonDecode((request as http.Request).body);
    final row = (body is List ? body.single : body) as Map<String, dynamic>;
    final id = row['id'] as String;
    posted.add(id);
    if (stored.contains(id)) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'code': '23505',
            'details': null,
            'hint': null,
            'message': 'duplicate key value violates unique constraint '
                '"$constraint"',
          }))),
          409,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    stored.add(id);
    if (loseNext) {
      loseNext = false;
      throw http.ClientException(
          'Connection closed before full header was '
          'received',
          request.url);
    }
    return http.StreamedResponse(const Stream.empty(), 201, request: request);
  }
}

Future<void> _until(bool Function() done, String what) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 10)) fail('never: $what');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  final server = _Server();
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

  Future<void> log(NutritionService s, {double servings = 1}) => s.logMeal(
      mealType: 'lunch',
      foodName: 'Rice',
      calories: 200 * servings,
      protein: 4 * servings,
      carbs: 44 * servings,
      fat: 1 * servings,
      servingSize: 150 * servings,
      servingUnit: 'g');

  Iterable<Map<String, dynamic>> mealAwards() => server
      .writes('award_points')
      .map((w) => w.row)
      .where((r) => r['p_action'] == 'meal_log');

  group('the service', () {
    test('a retry after a lost answer stores ONE row, and does not throw',
        () async {
      final svc = NutritionService();
      server.loseNext = true;
      await expectLater(log(svc), throwsA(anything),
          reason: 'premise: the answer was lost');
      expect(server.stored, hasLength(1),
          reason: 'premise: the meal WAS stored');

      await log(svc); // the member taps Log again
      expect(server.posted, hasLength(2), reason: 'premise: it was sent again');
      expect(server.stored, hasLength(1),
          reason: 'THE defect: the retry stored a second row');
      expect(server.posted.toSet(), {server.stored.single},
          reason: 'the retry names the same row');
      await _until(() => mealAwards().isNotEmpty, 'the award');
      expect(mealAwards().map((r) => r['p_ref_id']).toSet(),
          {server.stored.single},
          reason: "the award goes on, for the stored row (server-deduped)");
    });

    test(
        'control: the same food logged again after it was logged is a new meal',
        () async {
      final svc = NutritionService();
      await log(svc);
      await log(svc);
      expect(server.stored, hasLength(2));
      expect(server.stored.toSet(), hasLength(2));
    });

    test('control: after a failure, a different meal is its own row', () async {
      final svc = NutritionService();
      server.loseNext = true;
      await expectLater(log(svc), throwsA(anything));
      await log(svc, servings: 2); // the member changed the servings
      expect(server.stored, hasLength(2));
      expect(server.stored.toSet(), hasLength(2));
    });

    test('a 23505 on any other constraint is not taken as "stored"', () async {
      final svc = NutritionService();
      server.loseNext = true;
      await expectLater(log(svc), throwsA(anything));
      server.constraint = 'nutrition_logs_some_other_key';
      await expectLater(log(svc), throwsA(anything),
          reason: 'only the row id being taken says the first try landed');
    });
  });

  group("the meals dashboard's Log sheet", () {
    Future<void> settle(WidgetTester t, [int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('Log, a lost answer, Log again: one meal', (t) async {
      // 500 wide, as the other meal-sheet tests (CN-11).
      t.view
        ..physicalSize = const Size(500, 1600)
        ..devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      var logged = 0;
      await t.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: AddMealSheet(onLogged: () => logged++)),
        ),
      ));
      await settle(t);
      await t.tap(find.text('Brown Rice').first);
      await settle(t);
      expect(find.text('Log Brown Rice'), findsOneWidget,
          reason: 'premise: the detail');

      server.loseNext = true;
      await t.tap(find.text('Log Brown Rice'));
      await settle(t);
      expect(find.text('Could not log meal.'), findsOneWidget,
          reason: 'premise: the answer was lost');
      expect(server.stored, hasLength(1), reason: 'premise: it was stored');

      await t.tap(find.text('Log Brown Rice'));
      await settle(t);
      expect(server.posted, hasLength(2), reason: 'premise: Log again');
      expect(server.stored, hasLength(1),
          reason: 'THE defect: the retry stored a second meal');
      expect(logged, 1, reason: 'the sheet took it as logged');
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 6));
    });
  });
}
