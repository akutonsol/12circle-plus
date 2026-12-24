import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 18 · WK-F7 of the Mission 17 workout review: `planProgram` returned
// null without a trace when `plan_program` answered something that is not a
// plan (null, a list: e.g. a missing or older RPC). A thrown call is reported
// (M17 WK-3); this one was not, so the coach saw "Planning failed" and the
// failure log had nothing. Now it is reported too. The screen's words are
// unchanged (the copy half of WK-F7 is an owner question).
//
// MOCKED (fake PostgREST). HOW TO SEE IT FAIL: before_copies/wk7/
// (failfirst/m18_wk7_prefix.log).

class _Rpc extends RowCheckingPostgrest {
  _Rpc() : super('00000000-0000-4000-8000-0000000018f7');
  Object? answer;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rpc/plan_program')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(answer))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Rpc();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  for (final (what, answer) in [
    ('null', null),
    ('a list', <Object>[]),
    ('a string', 'plan'),
  ]) {
    test('an answer that is not a plan ($what): null, and reported', () async {
      server.answer = answer;
      final plan = await CoachProgramService().planProgram({'weeks': 8});
      expect(plan, isNull);
      expect(reported.map((f) => f.origin), ['CoachProgramService.planProgram'],
          reason: 'THE defect: returned null with nothing recorded');
    });
  }

  test('control: a plan is returned, nothing reported', () async {
    server.answer = {'duration_weeks': 8, 'mesocycles': []};
    final plan = await CoachProgramService().planProgram({'weeks': 8});
    expect(plan, {'duration_weeks': 8, 'mesocycles': []});
    expect(reported, isEmpty);
  });
}
