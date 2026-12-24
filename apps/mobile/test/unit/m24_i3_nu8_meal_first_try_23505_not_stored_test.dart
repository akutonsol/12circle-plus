import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 24 · Item 3 · batch FIKD · M23-NU-8 (review FIX_REVIEW_P3_NU): no
// test killed a mutant that drops `retry &&` from E-11's "stored" test in
// NutritionService.logMeal.
//
// E-11 takes the primary key's 23505 as "the first try was stored" only for
// a RETRY of the meal just tried: then the id is the first try's. On a FIRST
// try the id is new, so a 23505 on it says another row already holds that
// id (a collision), not that this meal was stored; it must fail the log, and
// no award may be asked for a row that is not this meal. This pins that.
//
// Test-only: it passes on the current code; the mutant it kills is in
// notes.md (M23-NU-8). Real NutritionService over MemberSwitchServer, whose
// nutrition_logs answers 409 23505 on nutrition_logs_pkey for an id it holds,
// as PostgREST does. MOCKED.

class _Server extends MemberSwitchServer {
  /// The ids nutrition_logs holds, in the order stored.
  final stored = <String>[];

  /// The id each nutrition_logs POST named.
  final posted = <String>[];

  /// The next POST's id is already held by another row (it was stored
  /// before, under that id): answered as PostgREST answers a taken key.
  bool nextIdTaken = false;

  @override
  void reset() {
    super.reset();
    stored.clear();
    posted.clear();
    nextIdTaken = false;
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
    final taken = nextIdTaken || stored.contains(id);
    nextIdTaken = false;
    if (taken) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'code': '23505',
            'details': 'Key (id)=($id) already exists.',
            'hint': null,
            'message': 'duplicate key value violates unique constraint '
                '"nutrition_logs_pkey"',
          }))),
          409,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    stored.add(id);
    return http.StreamedResponse(const Stream.empty(), 201, request: request);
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

  Future<void> log(NutritionService s) => s.logMeal(
      mealType: 'lunch',
      foodName: 'Rice',
      calories: 200,
      protein: 4,
      carbs: 44,
      fat: 1,
      servingSize: 150,
      servingUnit: 'g');

  Iterable<Object?> mealAwards() => server
      .writes('award_points')
      .map((w) => w.row)
      .where((r) => r['p_action'] == 'meal_log')
      .map((r) => r['p_ref_id']);

  test(
      'a FIRST try answered 23505 on the primary key is not taken as stored: '
      'it fails, and nothing is awarded for it', () async {
    final svc = NutritionService();
    server.nextIdTaken = true;
    Object? thrown;
    try {
      await log(svc);
    } catch (e) {
      thrown = e;
    }
    expect(server.posted, hasLength(1), reason: 'premise: one try');
    expect(server.stored, isEmpty, reason: 'premise: this meal was not stored');
    expect(thrown, isA<PostgrestException>(),
        reason: 'the id being taken on a first try says nothing about this '
            'meal; the member is told it was not logged');
    expect((thrown as PostgrestException).code, '23505');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(mealAwards(), isEmpty,
        reason: 'no award for a row that is not this meal');
  });

  test('control: a first try that is stored is logged, and awarded once',
      () async {
    final svc = NutritionService();
    await log(svc);
    expect(server.stored, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(mealAwards(), [server.stored.single]);
  });
}
