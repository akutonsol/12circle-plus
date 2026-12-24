import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/finite_number.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';

// Mission 25 · W2b · E (REVIEW_W1 F6): W1's premise (NUM-06, NUM-07) put a
// huge stored value on the wire as the literal `1e400`. PostgREST renders a
// stored `numeric` through numeric_out, i.e. as a plain integer of 401
// digits (10^400), not in exponent form. This pins what that wire form
// decodes to, and what `finiteNumberOrNull` (M22 · X-01) then does with it:
//   * the JSON decoder reads an integer literal too large for an int as a
//     double, so 10^400 arrives as Infinity (and -10^400 as -Infinity);
//   * finiteNumberOrNull reads it as no value and records it with its label,
//     as it does for "Infinity";
//   * through the real client (postgrest's own decode) and a real reader
//     (today's nutrition totals), the row counts as 0, as a missing value;
//   * controls: an integer of 20 digits (beyond an int, finite as a double)
//     and one of 309 digits (10^308, the largest power of ten a double holds)
//     are read as those numbers, with no record.
//
// MOCKED: MemberSwitchServer, whose rows are sent as JSON; `_Digits` turns the
// string "__digits__" (or "__-digits__") in a nutrition_logs answer into the
// bare 401-digit JSON integer, as PostgREST would send such a stored value.
// This pins behaviour already in the code (it passes on BASE); the mutants
// impl/W2b/logs/mut_E_* show it is what it pins.

final _digits401 = '1${'0' * 400}';
final _digits309 = '1${'0' * 308}';
const _digits20 = '12345678901234567890';

class _Digits extends MemberSwitchServer {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await super.send(request);
    if (request.method != 'GET' ||
        !request.url.path.endsWith('/nutrition_logs')) {
      return res;
    }
    final text = (await res.stream.bytesToString())
        .replaceAll('"__-digits__"', '-$_digits401')
        .replaceAll('"__digits__"', _digits401);
    return http.StreamedResponse(
        Stream.value(utf8.encode(text)), res.statusCode,
        request: request, headers: res.headers);
  }
}

void main() {
  final server = _Digits();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> records() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') '${f.error}',
      ]..sort();

  group('the wire form: a 401-digit integer literal', () {
    test('premise: it decodes as a double, Infinity (not an int, no error)',
        () {
      expect(_digits401.length, 401);
      final v = (jsonDecode('[$_digits401]') as List).single;
      expect(v, isA<double>());
      expect(v, double.infinity);
      final neg = (jsonDecode('[-$_digits401]') as List).single;
      expect(neg, double.negativeInfinity);
    });

    test('finiteNumberOrNull reads it as no value, and records it', () {
      final v = (jsonDecode('{"v": $_digits401}') as Map)['v'];
      expect(finiteNumberOrNull(v, 'nutrition_logs.calories d1'), isNull);
      final neg = (jsonDecode('{"v": -$_digits401}') as Map)['v'];
      expect(finiteNumberOrNull(neg, 'nutrition_logs.calories d2'), isNull);
      expect(records(), [
        'Bad state: nutrition_logs.calories d1 is not a finite number: '
            'Infinity',
        'Bad state: nutrition_logs.calories d2 is not a finite number: '
            '-Infinity',
      ]);
    });

    test(
        'control: 20 digits (beyond an int) and 309 digits (10^308) are read '
        'as those numbers, with no record', () {
      final big = (jsonDecode('[$_digits20]') as List).single;
      expect(finiteNumberOrNull(big, 'x'), 12345678901234567890.0);
      final max = (jsonDecode('[$_digits309]') as List).single;
      expect(finiteNumberOrNull(max, 'x'), 1e308);
      expect(records(), isEmpty);
    });
  });

  group("through the client and a reader (today's nutrition totals)", () {
    Map<String, Object?> log(String id, Map<String, Object?> v) => {
          'id': id,
          'user_id': memberA,
          'food_name': 'F',
          'meal_type': 'lunch',
          'logged_at': DateTime.now().toUtc().toIso8601String(),
          ...v,
        };

    void seed(List<Map<String, Object?>> logs) =>
        server.rows['nutrition_logs'] = {memberA: logs};

    test('premise: the client hands the row over with Infinity', () async {
      seed([
        log('d9', {'calories': '__digits__'})
      ]);
      final rows = await NutritionService().getTodayLogs();
      expect(rows.single['calories'], double.infinity);
    });

    test('the row counts as 0, as a missing value, and is recorded with it',
        () async {
      seed([
        log('d3', {
          'calories': '__digits__',
          'protein': '__-digits__',
          'carbs': 0,
          'fat': 0,
        }),
        log('d4', {'calories': 400, 'protein': 30, 'carbs': 50, 'fat': 5}),
      ]);
      final totals = await NutritionService().getTodayTotals();
      expect(totals,
          {'calories': 400.0, 'protein': 30.0, 'carbs': 50.0, 'fat': 5.0});
      expect(records(), [
        'Bad state: nutrition_logs.calories d3 is not a finite number: '
            'Infinity',
        'Bad state: nutrition_logs.protein d3 is not a finite number: '
            '-Infinity',
      ]);
    });
  });
}
