import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · X2b · REVIEW_I4_X2 F7: since I4_X2 (PS-I4-05 (c))
// `deleteExercise` reads the coach's own voice note before the delete, and
// that read's failure was recorded at once (`deleteExercise.cleanup`). Offline,
// the read fails and then the delete fails for the same reason, recorded
// again (`deleteExercise`): one failed delete, two records.
//
// The lookup's failure now matters only for what the cleanup could not do:
// it is recorded once the delete's outcome is known, unless the delete failed
// for the same reason (both got no answer), when the delete's own
// record is the one record. A lookup that failed before a delete that worked
// is still recorded (the note may be left), and a delete that was answered
// keeps both records as before.
//
// MOCKED: support/failing_reads_postgrest.dart (reads per table, DELETE per
// deleteMode).
// HOW TO SEE IT FAIL: custom_exercise_service.dart from cplus-run/mission24/
// impl/I4_X2b/before/ (logs/I4-X2b-F7_before.log).

const _uid = '00000000-0000-4000-8000-0000000c4417';
const _path = 'voice/$_uid/ex-1-1700000000000.m4a';

void main() {
  late FailingReadsPostgrest server;
  final reported = <AppFailure>[];
  late CustomExerciseService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = FailingReadsPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.reads['coach_exercise_media'] = {'voice_url': _path};
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService();
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);

  test('offline: the lookup and the delete both fail -> ONE record', () async {
    server
      ..failReads['coach_exercise_media'] = ReadFailure.network
      ..deleteMode = WriteMode.network;
    expect(await svc.deleteExercise('ex-1'), isFalse);
    expect(server.readCounts['coach_exercise_media'], isNonZero,
        reason: 'premise (postgrest retries a GET that never got an answer)');
    expect(server.writes.where((w) => w.startsWith('DELETE ')), isNotEmpty,
        reason: 'premise: the delete was tried');
    expect(origins(), ['CustomExerciseService.deleteExercise'],
        reason: 'F7: one failed delete was recorded twice');
    expect(reported.single.error, isA<http.ClientException>());
    expect(svc.lastError, isA<http.ClientException>(),
        reason: 'what is said is the delete failure, as before');
  });

  test(
      'control: the lookup failed offline, the delete then worked -> the '
      'lookup failure is still recorded (the note may be left)', () async {
    server.failReads['coach_exercise_media'] = ReadFailure.network;
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(origins(), ['CustomExerciseService.deleteExercise.cleanup']);
    expect(svc.lastError, isNull);
  });

  test(
      'control: the lookup failed offline, the delete was answered (0 rows) '
      '-> both recorded, as before', () async {
    server
      ..failReads['coach_exercise_media'] = ReadFailure.network
      ..deleteMode = WriteMode.zeroRows;
    expect(await svc.deleteExercise('ex-1'), isFalse);
    expect(origins(), [
      'CustomExerciseService.deleteExercise.cleanup',
      'CustomExerciseService.deleteExercise',
    ]);
  });

  test(
      'control: both answered with a server error -> both recorded, as '
      'before', () async {
    server
      ..failReads['coach_exercise_media'] = ReadFailure.server
      ..deleteMode = WriteMode.serverError;
    expect(await svc.deleteExercise('ex-1'), isFalse);
    expect(origins(), [
      'CustomExerciseService.deleteExercise.cleanup',
      'CustomExerciseService.deleteExercise',
    ]);
  });

  test('control: the delete fails offline after a lookup that worked',
      () async {
    server.deleteMode = WriteMode.network;
    expect(await svc.deleteExercise('ex-1'), isFalse);
    expect(origins(), ['CustomExerciseService.deleteExercise']);
  });
}
