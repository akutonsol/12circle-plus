import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 26 · W3 · REVIEW_TIDY3 T-3 (P3, observability): a stored voice
// value that names a coach-media path the signer refuses (M25 · TIDY3: not
// `voice/…` with every segment URL-parse-stable) returned null with
// `lastError` null and left NO record. FIX4b's sibling refusal on the
// coach's client page records each one
// (`clientDetailProvider.photoOutsideClientFolder`). Scenario: a coach's row
// holds `voice/%2e%2e/<x>/a.m4a`, written through the API; the client's
// player falls through to its existing `UrlSource(widget.url)` fallback,
// fails into the existing `_failed` state, and nobody can tell why.
//
// Now each refusal is recorded once, silently, under
// `CustomExerciseService.signedCoachVoiceUrl.refused`, with a fixed message
// that never carries the path. What the caller sees is unchanged: null, and
// `lastError` null (coach_voice.dart keeps its existing fallback; no new
// text). A value that is not a coach-media reference at all (the signer's
// `path == null`, e.g. `https://example.com/a.m4a`) stays silent, as
// exercise_service_failures_recorded_test pins.
//
// MOCKED: the network (support/row_checking_postgrest.dart, plus a sign
// answer here). HOW TO SEE IT FAIL: custom_exercise_service.dart from
// cplus-run/mission26/impl/W3/before/ (logs/T3_before.log).

const _uid = '00000000-0000-4000-8000-00000000f0c5';
const _other = '00000000-0000-4000-8000-00000000f0d6';
const _origin = 'CustomExerciseService.signedCoachVoiceUrl.refused';
const _bucket = '/storage/v1/object/sign/coach-media/';
const _public =
    'https://abcd.supabase.co/storage/v1/object/public/coach-media/';

/// One stored value per refusal shape: each names a coach-media path (bare
/// or legacy URL) that is not a plain `voice/…` path.
const _refusals = <String, String>{
  'encoded dot-dot (bare)': 'voice/%2e%2e/$_other/a.m4a',
  'backslash climb (bare)': 'voice/..\\$_other\\a.m4a',
  'climb above /object/sign/ (bare)':
      'voice/%2e%2e/%2e%2e/%2e%2e/coach-media/voice/$_other/x.m4a',
  'empty second segment': 'voice/',
  'empty segment': 'voice//a.m4a',
  'leading dot': 'voice/$_uid/.hidden.m4a',
  'unicode': 'voice/$_uid/ä.m4a',
  'space': 'voice/$_uid/a b.m4a',
  'encoded slash': 'voice/$_uid/a%2fb.m4a',
  'legacy URL, encoded dot-dot': '${_public}voice/%2e%2e/$_other/a.m4a',
  'legacy URL, another object': '${_public}video/$_uid/a.mp4',
  'legacy URL, one segment': '${_public}voice',
  'legacy URL, leaves the bucket':
      '$_public%2e%2e/progress-photos/$_other/front.jpg',
};

/// Not a coach-media reference at all: silent, as before.
const _notReferences = <String>[
  'https://example.com/a.m4a',
  'progress/a.m4a',
  'VOICE/$_uid/a.m4a',
  '/voice/$_uid/a.m4a',
  '',
];

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  final storage = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.startsWith('/storage/v1/')) storage.add(request.url);
    if (request.method == 'POST' && path.startsWith(_bucket)) {
      final object = path.substring('/storage/v1/object/sign/'.length);
      return http.StreamedResponse(
          Stream.value(utf8.encode(
              jsonEncode({'signedURL': '/object/sign/$object?token=t'}))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  late _Server server;
  late CustomExerciseService svc;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.storage.clear();
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService();
  });
  tearDown(resetFailureSink);

  _refusals.forEach((name, stored) {
    test(
        'refused ($name): recorded once, never the path; the answer is '
        'unchanged', () async {
      final url = await svc.signedCoachVoiceUrl(stored);
      expect(url, isNull);
      expect(svc.lastError, isNull,
          reason: 'as a value that is not a coach-media reference');
      expect(server.storage, isEmpty, reason: 'nothing signed');
      expect(reported.map((f) => f.origin), [_origin],
          reason: 'THE defect: a refused voice value left no record');
      final f = reported.single;
      expect(f.error, isA<StateError>());
      final said = '${f.error} ${f.context ?? ''}';
      for (final part in [_other, _uid, '%2e', 'progress-photos', 'm4a']) {
        expect(said, isNot(contains(part)), reason: 'never the path');
      }
    });
  });

  test('each call that refuses is recorded once (two calls, two records)',
      () async {
    await svc.signedCoachVoiceUrl(_refusals.values.first);
    await svc.signedCoachVoiceUrl(_refusals.values.first);
    expect(reported.map((f) => f.origin), [_origin, _origin]);
  });

  for (final stored in _notReferences) {
    test('control: not a coach-media reference, silent: "$stored"', () async {
      expect(await svc.signedCoachVoiceUrl(stored), isNull);
      expect(svc.lastError, isNull);
      expect(server.storage, isEmpty);
      expect(reported, isEmpty);
    });
  }

  test("control: the app's own voice note signs, nothing recorded", () async {
    final url =
        await svc.signedCoachVoiceUrl('voice/$_uid/ch1-1700000000000.m4a');
    expect(url, isNotNull);
    expect([for (final u in server.storage) u.path],
        ['${_bucket}voice/$_uid/ch1-1700000000000.m4a']);
    expect(reported, isEmpty);
  });
}
