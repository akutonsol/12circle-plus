import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · H-10 (category-1 part) · review-action failures were
// unrecorded.
//
// reviewExercise, reviewAttribute and reviewIntelligence caught every failure
// as `catch (e) { lastError = e; return false; }` — the editor saw a generic
// snackbar and nothing was recorded anywhere. They now go through the
// service's own `_failed(origin, e, st)`: recorded once, under a precise
// origin, and left in lastError/recordedError as before. The snackbar copy is
// unchanged (distinct copy is an owner decision).
//
// MOCKED: FailingReadsPostgrest plus a per-RPC refusal (403, 42501
// "forbidden"); the failure sink.
// HOW TO SEE IT FAIL: put back `catch (e) { lastError = e; return false; }`
// in the three methods — nothing is recorded.

const _uid = '00000000-0000-4000-8000-0000000a2310';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);

  /// RPC names answered with a 403 refusal.
  final refused = <String>{};

  @override
  void reset() {
    super.reset();
    refused.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final name = request.url.pathSegments.last;
    if (request.method == 'POST' &&
        request.url.path.contains('/rpc/') &&
        refused.contains(name)) {
      return http.StreamedResponse(
          Stream.value(utf8
              .encode(jsonEncode({'code': '42501', 'message': 'forbidden'}))),
          403,
          request: request,
          headers: {'content-type': 'application/json'});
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
  });
  tearDown(resetFailureSink);

  final cases =
      <String, (String, Future<bool> Function(CustomExerciseService))>{
    'reviewExercise': (
      'review_exercise_content',
      (s) => s.reviewExercise('ex-1', 'approved')
    ),
    'reviewAttribute': (
      'review_attribute',
      (s) => s.reviewAttribute('ex-1', 'primary_muscle', 'approved')
    ),
    'reviewIntelligence': (
      'review_intelligence',
      (s) => s.reviewIntelligence('ex-1', 'approved')
    ),
  };

  for (final MapEntry(key: method, value: (rpc, call)) in cases.entries) {
    test('$method: a refused review is recorded once and left in lastError',
        () async {
      server.refused.add(rpc);
      expect(await call(svc), isFalse);
      expect(reported.map((f) => f.origin), ['CustomExerciseService.$method'],
          reason: 'THE defect: a failed review action was recorded nowhere');
      final e = reported.single.error;
      expect(e, isA<PostgrestException>());
      expect((e as PostgrestException).code, '42501');
      expect(svc.lastError, same(e), reason: 'lastError still carries it');
      expect(svc.recordedError, same(e),
          reason: 'a caller can tell it is already recorded (P0-FL-59d)');
    });

    test('$method: control: an accepted review records nothing', () async {
      expect(await call(svc), isTrue);
      expect(reported, isEmpty);
    });
  }
}
