import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · H-06 (category-1 part) · observability counts were the
// length of a capped list.
//
// platformObservability counted rows as `select('id').limit(10000)` and
// `.length`: the answer could never exceed what one response carries
// (PostgREST's max-rows, or the 10000 limit), so a table past that cap was
// shown as the cap. The counts now ask the server for the exact count
// (`count(CountOption.exact)`, the precedent in qa_suites.dart), which
// PostgREST answers in Content-Range. Filters are still sent; a failed count
// is still null, listed and recorded (P0-FL-50a).
//
// MOCKED: a fake PostgREST that, like the real one, caps a list at 1000 rows
// and answers a count request (`Prefer: count=exact`) in Content-Range.
// HOW TO SEE IT FAIL: put back `final r = await q.limit(10000); return
// (r as List).length;` — the count reads 1000.

const _uid = '00000000-0000-4000-8000-0000000a2306';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);

  /// Table → how many rows it holds.
  final rows = <String, int>{};

  /// Table → the query strings it was read or counted with.
  final queries = <String, List<String>>{};

  /// Tables whose count the server refuses (500).
  final refuse = <String>{};

  @override
  void reset() {
    super.reset();
    rows.clear();
    queries.clear();
    refuse.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final table = path.split('/').last;
    final isRead = request.method == 'GET' || request.method == 'HEAD';
    if (isRead && path.contains('/rest/v1/') && rows.containsKey(table)) {
      (queries[table] ??= []).add(request.url.query);
      if (refuse.contains(table)) {
        // M24 · M23-R2-8: a HEAD (`.count()`) is refused with no body, as
        // every HEAD answer is (FailingReadsPostgrest does the same); a GET
        // carries PostgREST's JSON error.
        if (request.method == 'HEAD') {
          return http.StreamedResponse(const Stream.empty(), 500,
              request: request);
        }
        return http.StreamedResponse(
            Stream.value(utf8
                .encode(jsonEncode({'code': 'XX000', 'message': 'refused'}))),
            500,
            request: request,
            headers: {'content-type': 'application/json'});
      }
      final n = rows[table]!;
      final wantsCount =
          request.headers['Prefer']?.contains('count=exact') ?? false;
      final shown = n < 1000 ? n : 1000; // PostgREST's max-rows
      final range = shown == 0 ? '*' : '0-${shown - 1}';
      final headers = {
        'content-type': 'application/json',
        'content-range': '$range/${wantsCount ? n : '*'}',
      };
      if (request.method == 'HEAD') {
        return http.StreamedResponse(const Stream.empty(), 200,
            request: request, headers: headers);
      }
      final body = [
        for (var i = 0; i < shown; i++) {'id': 'r$i'}
      ];
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: request, headers: headers);
    }
    return super.send(request);
  }
}

void main() {
  late _Server server;
  final reported = <AppFailure>[];
  late CustomExerciseService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService();
    server.rows
      ..['workout_programs'] = 0
      ..['decision_traces'] = 0
      ..['predictions'] = 0
      ..['communications'] = 0;
  });
  tearDown(resetFailureSink);

  test('a count past one response\'s cap is the exact count, not the cap',
      () async {
    server.rows['decision_traces'] = 1500;
    final d = await svc.platformObservability();
    expect(d['decision_traces'], 1500,
        reason: 'THE defect: the length of a capped list (1000)');
    expect(d['failed'], isEmpty);
    expect(reported, isEmpty);
  });

  test('a filtered count still sends its filters', () async {
    server.rows['workout_programs'] = 2400;
    final d = await svc.platformObservability();
    expect(d['programs_generated'], 2400);
    expect(server.queries['workout_programs']!.single,
        contains('engine_generated=eq.true'));
  });

  test('control: a small table counts as before; an empty one is 0', () async {
    server.rows['predictions'] = 7;
    final d = await svc.platformObservability();
    expect(d['predictions'], 7);
    expect(d['decision_traces'], 0, reason: 'an empty table IS 0');
  });

  test('control: a refused count is still unknown, listed and recorded',
      () async {
    server.refuse.add('decision_traces');
    final d = await svc.platformObservability();
    expect(d['decision_traces'], isNull, reason: 'a failed count is not 0');
    expect(d['failed'], contains('decision_traces'));
    expect(
        reported.map((f) => f.origin),
        contains(
            'CustomExerciseService.platformObservability.decision_traces'));
  });
}
