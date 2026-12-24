import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// Mission 24 · Item 4 · PS-I4-05 (a) and (b), the service half: how a
// recording no row names is removed (`discardUnsavedCoachVoice`, and
// `setCoachVoice(replaces:)` once the row names the new one).
//
// The removal follows `clearCoachVoice` (SEC-VOICE-1) and chat's
// `_removeOrphan`: `remove` does not throw for an object it may not delete,
// so an empty answer is checked with a `list`; gone is fine, still there is
// a failure. Unlike a cleared note, these failures are RECORDED, never said
// and never put in `lastError`: the caller's own outcome is unchanged. Only
// the coach's own `voice/<uid>/<name>`, and nothing is asked as another
// account.
//
// NOT FAIL-FIRST (I4_X2): `discardUnsavedCoachVoice` and `replaces:` were
// new in that change. The fail-first evidence is test/widget/m24_i4_05_coach
// _voice_orphans_test.dart and test/unit/m24_i4_05_delete_exercise_voice
// _test.dart.
//
// X2b (REVIEW_I4_X2 F1): the unsaved recording is removed only when the save
// is KNOWN not to have written it: no row answered, or the database refused
// it (`writeRefused`, the transformation upload's `_refused` rule). A 500 /
// XX000, a lost connection, a gateway status with no code of its own or a
// code that says the server went away say nothing about the write: the row
// may name the recording, so it is KEPT, and the save failure's one record
// names it. These cases ARE fail-first (logs/I4-X2b-F1_before.log).
//
// MOCKED: support/row_checking_postgrest.dart with a `coach-media` bucket
// answered here as Supabase Storage answers, and the overlay upsert answered
// here, when [_Bucket.upsert] is set, as PostgREST (or a gateway in front of
// it) answers a refusal or a failure.

const _uid = '00000000-0000-4000-8000-0000000c4415';
const _other = '00000000-0000-4000-8000-0000000c4416';
const _new = 'voice/$_uid/ex-1-1700000009999.m4a';
const _old = 'voice/$_uid/ex-1-1700000000000.m4a';

/// PostgREST's answer to a write row-level security refuses.
const _rls = (
  403,
  {
    'code': '42501',
    'details': null,
    'hint': null,
    'message': 'new row violates row-level security policy for table '
        '"coach_exercise_media"',
  }
);

enum _Remove { removes, refuses, throws }

class _Bucket extends RowCheckingPostgrest {
  _Bucket() : super(_uid);

  final objects = <String>{};
  _Remove remove = _Remove.removes;
  final calls = <String>[];
  final removals = <List<Object?>>[];

  /// X2b · when set, the overlay upsert's answer: a status and a body (a
  /// String is sent as plain text, as a gateway answers).
  (int, Object)? upsert;

  @override
  void reset() {
    super.reset();
    objects.clear();
    remove = _Remove.removes;
    calls.clear();
    removals.clear();
    upsert = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    calls.add('${request.method} $path');
    final answer = upsert;
    if (answer != null &&
        path == '/rest/v1/coach_exercise_media' &&
        request.method == 'POST') {
      final (status, body) = answer;
      return body is String
          ? http.StreamedResponse(Stream.value(utf8.encode(body)), status,
              request: request, headers: {'content-type': 'text/plain'})
          : _json(body, status, request);
    }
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

  setUp(() async {
    await signInAs(_uid);
    server.reset();
    server.objects.addAll([_new, _old]);
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService()..lastError = 'the save failure';
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);

  group('discardUnsavedCoachVoice (a)', () {
    const origin = 'CustomExerciseService.discardUnsavedCoachVoice';

    /// What the failed save left in `lastError` (what the caller says).
    Object? said;

    /// X2b premise: the save of [path] failed first, the way [arrange] says
    /// (by default 0 rows: known not written). Its own record is cleared.
    Future<void> unsaved({String path = _new, void Function()? arrange}) async {
      (arrange ?? () => server.mode = WriteMode.zeroRows)();
      expect(await svc.setCoachVoice('ex-1', path, 1200, null), isFalse,
          reason: 'premise: the save failed');
      server
        ..mode = WriteMode.oneRow
        ..upsert = null;
      said = svc.lastError;
      expect(said, isNotNull, reason: 'premise');
      reported.clear();
    }

    Future<void> discard({String path = _new, String? owner = _uid}) =>
        svc.discardUnsavedCoachVoice(path, expectedUid: owner);

    // Known not written: removed.
    for (final (name, arrange) in <(String, void Function())>[
      ('0 rows', () => server.mode = WriteMode.zeroRows),
      ('refused, 403 42501', () => server.upsert = _rls),
      (
        'refused, 400 23514',
        () => server.upsert =
            (400, {'code': '23514', 'message': 'violates check constraint'})
      ),
    ]) {
      test(
          'the save is known not written ($name): removed, exactly that '
          'object, nothing recorded, lastError kept', () async {
        await unsaved(arrange: arrange);
        await discard();
        expect(server.removals, [
          [_new]
        ]);
        expect(server.objects, {_old}, reason: 'only the unsaved recording');
        expect(reported, isEmpty);
        expect(svc.lastError, said,
            reason: 'what the caller says is the save failure');
      });
    }

    // X2b · F1 · the outcome is unknown: kept, and the save's one record
    // names it.
    for (final (name, arrange) in <(String, void Function())>[
      ('500 XX000', () => server.mode = WriteMode.serverError),
      ('offline (ClientException)', () => server.mode = WriteMode.network),
      ('a gateway 504 with no code', () => server.upsert = (504, 'timed out')),
      (
        '503 PGRST000',
        () => server.upsert =
            (503, {'code': 'PGRST000', 'message': 'could not connect'})
      ),
      (
        '503 57P01',
        () => server.upsert =
            (503, {'code': '57P01', 'message': 'terminating connection'})
      ),
    ]) {
      test(
          'the save may have landed ($name): KEPT; the one record of the '
          'failure names it', () async {
        (arrange)();
        expect(await svc.setCoachVoice('ex-1', _new, 1200, null), isFalse,
            reason: 'premise');
        server
          ..mode = WriteMode.oneRow
          ..upsert = null;
        final failure = svc.lastError;
        expect(reported.map((f) => f.origin),
            ['CustomExerciseService.setCoachVoice'],
            reason: 'recorded once, as before');
        expect('${reported.single}', contains(_new),
            reason: 'the kept recording is findable from the record');
        await discard();
        expect(server.removals, isEmpty,
            reason: 'F1: the row may name it; removing it leaves every '
                'client a note that cannot play');
        expect(server.objects, {_new, _old});
        expect(reported, hasLength(1), reason: 'not recorded a second time');
        expect(svc.lastError, failure);
      });
    }

    test('no failed save of it before (a stray call): nothing is removed',
        () async {
      await discard();
      expect(server.removals, isEmpty);
      expect(reported, isEmpty);
    });

    test(
        'a save known not written was of ANOTHER recording: this one is not '
        'removed', () async {
      await unsaved(path: 'voice/$_uid/ex-1-1700000005555.m4a');
      await discard();
      expect(server.removals, isEmpty);
    });

    test('refused and still there: recorded with its path, not thrown',
        () async {
      await unsaved();
      server.remove = _Remove.refuses;
      await discard();
      expect(origins(), [origin]);
      expect('${reported.single.error}', contains(_new));
      expect(svc.lastError, said);
    });

    test('refused and already gone: nothing to record', () async {
      await unsaved();
      server
        ..remove = _Remove.refuses
        ..objects.remove(_new);
      await discard();
      expect(
          server.calls, contains('POST /storage/v1/object/list/coach-media'));
      expect(reported, isEmpty);
    });

    test('the removal throws: recorded', () async {
      await unsaved();
      server.remove = _Remove.throws;
      await discard();
      expect(origins(), [origin]);
      expect(svc.lastError, said);
    });

    test('another account is signed in: nothing is asked as them; recorded',
        () async {
      await unsaved();
      server.calls.clear();
      await signInAs(_other);
      await discard();
      expect(server.removals, isEmpty);
      expect(server.calls.where((c) => c.contains('/storage/')), isEmpty);
      expect(origins(), [origin]);
    });

    test('not this coach\'s own recording: never a removal, nothing recorded',
        () async {
      for (final p in [
        'voice/$_other/ex-1-1.m4a',
        'voice/$_uid/nested/ex-1-1.m4a',
        'coach-videos/$_uid/c/1.mp4',
        'https://evil.example/voice/$_uid/x.m4a',
      ]) {
        await unsaved(path: p);
        await discard(path: p);
      }
      expect(server.removals, isEmpty);
      expect(reported, isEmpty);
    });
  });

  group('setCoachVoice(replaces:) (b)', () {
    const origin = 'CustomExerciseService.setCoachVoice.cleanup';
    Future<bool> set({String? replaces}) =>
        svc.setCoachVoice('ex-1', _new, 1200, null, replaces: replaces);

    test('saved: the replaced recording is removed, after the row', () async {
      expect(await set(replaces: _old), isTrue);
      expect(server.removals, [
        [_old]
      ]);
      expect(server.objects, {_new});
      final upsert = server.calls
          .indexWhere((c) => c == 'POST /rest/v1/coach_exercise_media');
      final removal = server.calls
          .indexWhere((c) => c == 'DELETE /storage/v1/object/coach-media');
      expect(upsert, isNonNegative, reason: 'premise');
      expect(removal, greaterThan(upsert));
      expect(svc.lastError, isNull);
      expect(reported, isEmpty);
    });

    for (final m in [
      WriteMode.serverError,
      WriteMode.zeroRows,
      WriteMode.network
    ]) {
      test('not saved ($m): the replaced recording is KEPT', () async {
        server.mode = m;
        expect(await set(replaces: _old), isFalse);
        expect(server.removals, isEmpty);
        expect(origins(), ['CustomExerciseService.setCoachVoice']);
      });
    }

    test('refused (403 42501): the replaced recording is KEPT', () async {
      server.upsert = _rls;
      expect(await set(replaces: _old), isFalse);
      expect(server.removals, isEmpty);
      expect(server.objects, {_new, _old});
      expect(origins(), ['CustomExerciseService.setCoachVoice']);
    });

    test('the removal is refused: still saved; recorded, not said', () async {
      server.remove = _Remove.refuses;
      expect(await set(replaces: _old), isTrue);
      expect(svc.lastError, isNull);
      expect(origins(), [origin]);
      expect('${reported.single.error}', contains(_old));
    });

    test('control: nothing replaced, or the same recording -> no removal',
        () async {
      expect(await set(), isTrue);
      expect(await set(replaces: _new), isTrue);
      expect(server.removals, isEmpty);
      expect(reported, isEmpty);
    });

    test(
        'control: a replaced value that is not this coach\'s own is never '
        'removed', () async {
      expect(await set(replaces: 'voice/$_other/ex-1-1.m4a'), isTrue);
      expect(await set(replaces: 'https://evil.example/a.m4a'), isTrue);
      expect(server.removals, isEmpty);
      expect(reported, isEmpty);
    });
  });
}
