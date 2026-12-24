import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · TIDY3 · FIX4b note 2 / REVIEW_FIX4b R-3: the coach voice note
// signer signed whatever path a stored value named, after Dart had
// normalised the URL.
//
// `signedCoachVoiceUrl` (custom_exercise_service.dart) signs ONE object with
// `createSignedUrl`, i.e. `'$url/object/sign/coach-media/$path'` through
// `Uri.parse` (storage_client 2.5.6 storage_file_api.dart:362, fetch.dart:81),
// which decodes `%2e` to `.`, turns `\` into `/` and then removes dot
// segments. The path came from `coachVoiceSigningPath`: a stored bare path
// only had to start with `voice/`, and a legacy public URL gave whatever
// followed `/object/public/coach-media/`. So `voice/%2e%2e/<x>/a.m4a`,
// `voice/..\<x>\a.m4a`, a legacy URL naming `coach-media/%2e%2e/...` or a
// non-voice object had the coach-media bucket (or another bucket) sign an
// object that is not a voice note.
//
// Now the path signed (from either branch) must be `voice/…` with every
// segment made of characters a URL parse leaves exactly as they are
// (letters, digits, `_`, `-`, `.`, not starting with `.`): the rule FIX4b
// gave the client-photo and chat-media paths. It is sent byte for byte. The
// app's only writer (`voice/<uid>/<exerciseId>-<ms>.<ext>`, uploadCoachVoice)
// and its legacy public URL (getPublicUrl of that path) still sign. A
// refused value is treated as one that is not a coach-media reference: not
// signed, null, as before for such a value (the player's existing fallback).
// No new text.
//
// Proof, both levels: the URL storage_client builds, parsed as it parses
// it; and the service with the real storage_client, checking the request
// the fake server SEES. Every POST under `/storage/v1/object/sign/` is
// recorded, whatever the bucket (REVIEW_FIX4b R-1's lesson).
// MOCKED: the network (support/row_checking_postgrest.dart, plus a sign
// answer here).
// HOW TO SEE IT FAIL: custom_exercise_service.dart from
// cplus-run/mission25/impl/TIDY3/before/ (logs/VOICE_before.log).

const _uid = '00000000-0000-4000-8000-00000000f0c5';
const _other = '00000000-0000-4000-8000-00000000f0d6';
const _ex = '3a1b2c3d-4e5f-4a6b-9c8d-0e1f2a3b4c5d';
const _signs = '/storage/v1/object/sign/';
const _bucket = '${_signs}coach-media/';
const _public =
    'https://abcd.supabase.co/storage/v1/object/public/coach-media/';

/// The URL storage_client sends a single coach-media sign to, after its
/// `Uri.parse`.
Uri _parsed(String path) => Uri.parse('http://127.0.0.1:1$_bucket$path');

/// What the app wrote: a bare path (since SEC-VOICE-2) for a custom exercise
/// (uuid) and a built-in one, and the legacy public URL of the same shape.
const _accepted = <(String, String)>[
  ('voice/$_uid/$_ex-1700000000000.m4a', 'voice/$_uid/$_ex-1700000000000.m4a'),
  ('voice/$_uid/ch1-1700000000000.m4a', 'voice/$_uid/ch1-1700000000000.m4a'),
  ('voice/$_uid/ex-1-1700000000000.m4a', 'voice/$_uid/ex-1-1700000000000.m4a'),
  (
    '${_public}voice/$_uid/$_ex-1700000000000.m4a',
    'voice/$_uid/$_ex-1700000000000.m4a'
  ),
  (
    '${_public}voice/$_uid/ch1-1700000000000.m4a?download=',
    'voice/$_uid/ch1-1700000000000.m4a'
  ),
];

/// Values whose sign a URL parse sends for an object outside `voice/`, or
/// outside the bucket: (stored value, what the server would sign).
const _escapes = <(String, String)>[
  ('voice/%2e%2e/$_other/a.m4a', 'coach-media/$_other/a.m4a'),
  ('voice/%2E%2E/$_other/a.m4a', 'coach-media/$_other/a.m4a'),
  ('voice/.%2e/$_other/a.m4a', 'coach-media/$_other/a.m4a'),
  ('voice/%2e./$_other/a.m4a', 'coach-media/$_other/a.m4a'),
  ('voice/..\\$_other\\a.m4a', 'coach-media/$_other/a.m4a'),
  ('voice/x\\..\\..\\$_other\\a.m4a', 'coach-media/$_other/a.m4a'),
  (
    'voice/%2e%2e/%2e%2e/progress-photos/$_other/front.jpg',
    'progress-photos/$_other/front.jpg'
  ),
  ('${_public}voice/%2e%2e/$_other/a.m4a', 'coach-media/$_other/a.m4a'),
  ('${_public}voice/..\\$_other\\a.m4a', 'coach-media/$_other/a.m4a'),
  (
    '$_public%2e%2e/progress-photos/$_other/front.jpg',
    'progress-photos/$_other/front.jpg'
  ),
];

/// M26 · W3 · REVIEW_TIDY3 T-1: a value whose sign a URL parse CLIMBS above
/// `/object/sign/`, to `/object/coach-media/voice/<x>/x.m4a` (storage-api's
/// upload route), which the old recorder never saw.
const _climbsAboveSign =
    'voice/%2e%2e/%2e%2e/%2e%2e/coach-media/voice/$_other/x.m4a';

/// Refused too: not under `voice/` (a legacy URL naming another object),
/// an empty name, encoded `/` and `\`, and characters a parse encodes, cuts
/// at or that are not a plain name.
const _alsoRefused = <String>[
  '${_public}video/$_uid/a.mp4',
  '${_public}a.m4a',
  'voice/',
  'voice//a.m4a',
  'voice/$_uid/a%2fb.m4a',
  'voice/$_uid/a%5cb.m4a',
  'voice/$_uid/a b.m4a',
  'voice/$_uid/a?b.m4a',
  'voice/$_uid/a#b.m4a',
  'voice/$_uid/a;b.m4a',
  'voice/$_uid/ä.m4a',
  'voice/$_uid/.hidden.m4a',
  'VOICE/$_uid/a.m4a',
];

/// Answers every single sign, and notes the URL of each as the server sees
/// it (after storage_client's `Uri.parse`), whatever its bucket.
///
/// M26 · W3 · REVIEW_TIDY3 T-1: EVERY request under `/storage/v1/` is noted,
/// whatever its route (the signer makes no batch sign). Only signs were
/// noted, so a request a parse climbed above `/object/sign/` (e.g. to
/// `/object/coach-media/…`, storage-api's upload route) was never seen.
class _SeeingServer extends RowCheckingPostgrest {
  _SeeingServer() : super(_uid);

  final signed = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/storage/v1/')) signed.add(request.url);
    if (request.method == 'POST' && request.url.path.startsWith(_signs)) {
      final object = request.url.path.substring(_signs.length);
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
  group('the URL storage_client builds, parsed as it parses it', () {
    test('every accepted path is sent byte for byte', () {
      for (final (_, p) in _accepted) {
        expect(_parsed(p).path, '$_bucket$p', reason: p);
      }
    });

    test('premise: each escape is sent for an object outside voice/', () {
      for (final (stored, lands) in _escapes) {
        final p = CustomExerciseService.coachVoiceSigningPath(stored);
        expect(p, isNotNull, reason: 'premise: $stored resolves to a path');
        expect(_parsed(p!).path, '$_signs$lands', reason: stored);
      }
    });

    test('premise (T-1): this value climbs to the upload route', () {
      final p = CustomExerciseService.coachVoiceSigningPath(_climbsAboveSign);
      expect(p, _climbsAboveSign, reason: 'premise: resolves to itself');
      expect(_parsed(p!).path,
          '/storage/v1/object/coach-media/voice/$_other/x.m4a');
    });
  });

  late _SeeingServer server;
  late CustomExerciseService svc;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _SeeingServer();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.signed.clear();
    reported.clear();
    setFailureSink(reported.add);
    svc = CustomExerciseService();
  });
  tearDown(resetFailureSink);

  test("the app's own voice notes still sign, each byte for byte", () async {
    for (final (stored, p) in _accepted) {
      server.signed.clear();
      final url = await svc.signedCoachVoiceUrl(stored);
      expect(url, isNotNull, reason: stored);
      expect(server.signed.map((u) => u.path), ['$_bucket$p'], reason: stored);
    }
    expect(reported, isEmpty);
  });

  for (final (stored, lands) in _escapes) {
    test('an escape is not signed: $stored', () async {
      final url = await svc.signedCoachVoiceUrl(stored);
      expect(server.signed.map((u) => u.path), isEmpty,
          reason: 'THE defect: it signed $lands');
      expect(url, isNull);
      expect(svc.lastError, isNull,
          reason: 'as a value that is not a coach-media reference');
    });
  }

  test('a climb above /object/sign/ is not sent at all (REVIEW_TIDY3 T-1)',
      () async {
    final url = await svc.signedCoachVoiceUrl(_climbsAboveSign);
    expect(server.signed.map((u) => u.path), isEmpty,
        reason: 'it was sent to ${_parsed(_climbsAboveSign).path}');
    expect(url, isNull);
    expect(svc.lastError, isNull);
  });

  for (final stored in _alsoRefused) {
    test('not a plain voice path, not signed: $stored', () async {
      final url = await svc.signedCoachVoiceUrl(stored);
      expect(server.signed.map((u) => u.path), isEmpty);
      expect(url, isNull);
      expect(svc.lastError, isNull);
    });
  }

  test('control: a value that was never a coach-media reference', () async {
    expect(await svc.signedCoachVoiceUrl('https://example.com/a.m4a'), isNull);
    expect(await svc.signedCoachVoiceUrl('progress/a.m4a'), isNull);
    expect(server.signed, isEmpty);
  });
}
