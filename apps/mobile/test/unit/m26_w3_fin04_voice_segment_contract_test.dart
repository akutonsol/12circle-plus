import 'dart:convert';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';
import 'm26_w3_fin04_chat_segment_contract_test.dart'
    show acceptedSegments, refusedSegments;

// Mission 26 · W3 · M25-FIN-04: the shared URL-parse-stable segment contract
// (see m26_w3_fin04_chat_segment_contract_test.dart), pinned for the coach
// voice signer (`_signsAsChecked`, custom_exercise_service.dart) through the
// request the real storage_client sends. It runs unchanged on BASE and after
// the rule moved into lib/core/utils/storage_path_segment.dart, so the move
// is shown to change nothing.
//
// The voice shape rule stays local: at least two segments, the first is
// `voice`, any depth. A refused value is not signed (null); an accepted one
// is signed byte for byte. Whether a refusal is recorded is REVIEW_TIDY3
// T-3's (m26_w3_t3_voice_refusal_recorded_test.dart), not asserted here.
//
// Recorder: EVERY request under /storage/v1/ is noted (the signer makes no
// batch sign), so a request a parse lifts or climbs out of
// `/object/sign/coach-media/` cannot pass unseen (REVIEW_TIDY3 T-1).
// MOCKED: the network (support/row_checking_postgrest.dart, plus a sign
// answer here).

const _uid = '00000000-0000-4000-8000-00000000f0c5';
const _bucket = '/storage/v1/object/sign/coach-media/';
const _public =
    'https://abcd.supabase.co/storage/v1/object/public/coach-media/';

class _SeeingServer extends RowCheckingPostgrest {
  _SeeingServer() : super(_uid);

  /// Every storage request, whatever its route or bucket.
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

String _show(String s) => s.replaceAll('\n', r'\n').replaceAll('\t', r'\t');

void main() {
  late _SeeingServer server;
  late CustomExerciseService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _SeeingServer();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.storage.clear();
    svc = CustomExerciseService();
  });

  Future<void> expectAccepted(String stored, String path) async {
    final url = await svc.signedCoachVoiceUrl(stored);
    expect([for (final u in server.storage) u.path], ['$_bucket$path'],
        reason: 'signed once, byte for byte');
    expect(url, isNotNull);
    expect(svc.lastError, isNull);
  }

  Future<void> expectRefused(String stored) async {
    final url = await svc.signedCoachVoiceUrl(stored);
    expect([for (final u in server.storage) u.path], isEmpty,
        reason: 'no storage request at all');
    expect(url, isNull);
    expect(svc.lastError, isNull);
  }

  group('voice: a segment after voice/', () {
    for (final seg in acceptedSegments) {
      test('accepted as the file: ${_show(seg)}', () async {
        await expectAccepted('voice/$_uid/$seg', 'voice/$_uid/$seg');
      });
      test('accepted as a folder: ${_show(seg)}', () async {
        await expectAccepted('voice/$seg/x.m4a', 'voice/$seg/x.m4a');
      });
      test('accepted from a legacy URL: ${_show(seg)}', () async {
        await expectAccepted('${_public}voice/$_uid/$seg', 'voice/$_uid/$seg');
      });
    }
    refusedSegments.forEach((name, seg) {
      test('refused as the file ($name): ${_show(seg)}', () async {
        await expectRefused('voice/$_uid/$seg');
      });
      test('refused as a folder ($name): ${_show(seg)}', () async {
        await expectRefused('voice/$seg/x.m4a');
      });
    });
  });

  group('voice: path shape (stays local)', () {
    test('leading slash: not signed', () async {
      await expectRefused('/voice/$_uid/x.m4a');
    });
    test('trailing slash: refused', () async {
      await expectRefused('voice/$_uid/x.m4a/');
    });
    test('voice/ alone (an empty second segment): refused', () async {
      await expectRefused('voice/');
    });
    test('one segment (a legacy URL naming coach-media/voice): refused',
        () async {
      await expectRefused('${_public}voice');
    });
    test('any depth under voice/: accepted', () async {
      await expectAccepted('voice/$_uid/a/b/x.m4a', 'voice/$_uid/a/b/x.m4a');
    });
    test('first segment must be voice (case-sensitive)', () async {
      await expectRefused('${_public}Voice/$_uid/x.m4a');
      await expectRefused('${_public}video/$_uid/x.m4a');
    });
  });
}
