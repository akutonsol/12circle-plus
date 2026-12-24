import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 4 · PS-I4-05 (c) (REVIEW_I4_PAGINATION_STORAGE I4-05):
// deleting an exercise left the coach's voice note on it in storage.
//
// `coach_exercise_media` references the exercise `on delete cascade` (097),
// so `deleteExercise` took the overlay row -- the only record of the
// recording's path -- away with it, and the recording stayed in the public
// `coach-media` bucket, listable by any signed-in member under 199's read
// policy, with nothing left that could ever find it. SEC-VOICE-1's deletion
// arm (`clearCoachVoice`) removes the recording when the note is cleared;
// this is the same recording reached through the exercise's delete.
//
// The coach's own recording is now looked up first and removed once the
// exercise is deleted (coach-media's delete policy is the uploader's, 199:
// "coach media manage own", so it does not need the row). Only then: a delete
// that fails keeps the exercise AND its note. A removal that fails is
// recorded, not said -- the exercise WAS deleted, and the answer is unchanged.
// Other coaches' notes on the exercise are not this coach's to remove (owner
// work, see notes.md).
//
// MOCKED: support/failing_reads_postgrest.dart (reads per table, DELETE per
// deleteMode) with a `coach-media` bucket answered here as Supabase Storage
// answers: `remove` lists what it removed and does not throw for an object it
// may not delete; `list` with a search.
// HOW TO SEE IT FAIL: custom_exercise_service.dart from cplus-run/mission24/
// impl/I4_X2/before/ (logs/I4-05_before.log).

const _uid = '00000000-0000-4000-8000-0000000c4405';
const _path = 'voice/$_uid/ex-1-1700000000000.m4a';

enum _Remove { removes, refuses, throws }

class _Bucket extends FailingReadsPostgrest {
  _Bucket() : super(_uid);

  final objects = <String>{};
  _Remove remove = _Remove.removes;

  /// Every request, in order: `METHOD path`.
  final calls = <String>[];

  /// The `prefixes` of every storage removal.
  final removals = <List<Object?>>[];

  @override
  void reset() {
    super.reset();
    objects.clear();
    remove = _Remove.removes;
    calls.clear();
    removals.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    calls.add('${request.method} $path');
    if (path == '/storage/v1/object/coach-media' &&
        request.method == 'DELETE') {
      final prefixes = (jsonDecode((request as http.Request).body)
          as Map)['prefixes'] as List;
      removals.add(prefixes);
      switch (remove) {
        case _Remove.throws:
          return _json(
              {'message': 'refused', 'statusCode': '500'}, 500, request);
        case _Remove.refuses:
          return _json([], 200, request);
        case _Remove.removes:
          return _json([
            for (final p in prefixes)
              if (objects.remove(p)) {'name': p}
          ], 200, request);
      }
    }
    if (path == '/storage/v1/object/list/coach-media') {
      final q =
          jsonDecode((request as http.Request).body) as Map<String, Object?>;
      final folder = '${q['prefix']}/';
      return _json([
        for (final o in objects)
          if (o.startsWith(folder) &&
              o.substring(folder.length).contains('${q['search'] ?? ''}'))
            {'name': o.substring(folder.length), 'id': 'obj'}
      ], 200, request);
    }
    return super.send(request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late _Bucket server;
  final reported = <AppFailure>[];
  late CustomExerciseService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Bucket();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.objects.add(_path);
    server.reads['coach_exercise_media'] = {'voice_url': _path};
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService()..lastError = 'stale';
  });
  tearDown(resetFailureSink);

  int callAt(String prefix) =>
      server.calls.indexWhere((c) => c.startsWith(prefix));

  test('deleted: the coach\'s recording on it is removed, after the delete',
      () async {
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(
        server.removals,
        [
          [_path]
        ],
        reason: 'THE defect: the recording outlived the row that named it');
    expect(server.objects, isEmpty);
    expect(callAt('DELETE /storage/v1/object/coach-media'),
        greaterThan(callAt('DELETE /rest/v1/custom_exercises')),
        reason: 'removed only once the exercise is gone');
    expect(callAt('GET /rest/v1/coach_exercise_media'),
        lessThan(callAt('DELETE /rest/v1/custom_exercises')),
        reason: 'its path is read while the row still exists');
    expect(svc.lastError, isNull);
    expect(reported, isEmpty);
  });

  test('a legacy public URL on the row: its object is removed', () async {
    server.reads['coach_exercise_media'] = {
      'voice_url':
          'https://x.supabase.co/storage/v1/object/public/coach-media/$_path'
    };
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.removals, [
      [_path]
    ]);
  });

  for (final m in [WriteMode.zeroRows, WriteMode.serverError]) {
    test('the delete fails ($m): the note is KEPT with its exercise', () async {
      server.deleteMode = m;
      expect(await svc.deleteExercise('ex-1'), isFalse);
      expect(server.removals, isEmpty);
      expect(server.objects, {_path});
      expect(reported.map((f) => f.origin),
          ['CustomExerciseService.deleteExercise'],
          reason: 'the delete failure, recorded as before');
    });
  }

  test(
      'the removal is refused (nothing removed, still listed): recorded, not '
      'a failed delete', () async {
    server.remove = _Remove.refuses;
    expect(await svc.deleteExercise('ex-1'), isTrue,
        reason: 'the exercise was deleted');
    expect(svc.lastError, isNull, reason: 'nothing is said');
    expect(reported.map((f) => f.origin),
        ['CustomExerciseService.deleteExercise.cleanup']);
    expect('${reported.single.error}', contains(_path),
        reason: 'the leftover is findable from the record');
  });

  test('the removal throws: recorded, not a failed delete', () async {
    server.remove = _Remove.throws;
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(svc.lastError, isNull);
    expect(reported.map((f) => f.origin),
        ['CustomExerciseService.deleteExercise.cleanup']);
  });

  test('already absent: nothing to record', () async {
    server.objects.clear();
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.removals, [
      [_path]
    ]);
    expect(reported, isEmpty);
  });

  test(
      'the note cannot be looked up: the delete goes ahead as before and the '
      'lookup failure is recorded', () async {
    server.failReads['coach_exercise_media'] = ReadFailure.server;
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.removals, isEmpty);
    expect(svc.lastError, isNull);
    expect(reported.map((f) => f.origin),
        ['CustomExerciseService.deleteExercise.cleanup']);
  });

  test('control: no note on the exercise -> nothing is removed', () async {
    server.reads.remove('coach_exercise_media');
    expect(await svc.deleteExercise('ex-1'), isTrue);
    expect(server.removals, isEmpty);
    expect(reported, isEmpty);
  });

  test(
      'control: a stored value that is not this coach\'s recording is never '
      'a removal', () async {
    for (final v in [
      'voice/someone-else/ex-1-1.m4a',
      'https://evil.example/a.m4a',
      'coach-videos/$_uid/c/1.mp4',
    ]) {
      server.reads['coach_exercise_media'] = {'voice_url': v};
      expect(await svc.deleteExercise('ex-1'), isTrue);
    }
    expect(server.removals, isEmpty);
    expect(reported, isEmpty);
  });
}
