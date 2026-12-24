import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_coach_postgrest.dart';
import 'm26_w3_fin04_chat_segment_contract_test.dart'
    show acceptedSegments, refusedSegments;

// Mission 26 · W3 · M25-FIN-04: the shared URL-parse-stable segment contract
// (see m26_w3_fin04_chat_segment_contract_test.dart), pinned for the coach's
// client page (`_inClientFolder`, coach_ecosystem_provider.dart) through the
// requests the real storage_client sends. It runs unchanged on BASE and after
// the rule moved into lib/core/utils/storage_path_segment.dart, so the move
// is shown to change nothing.
//
// The page's own shape rule stays local: at least two segments, the first is
// the client's id, any depth. A refused row is not signed and is marked as a
// failed signature (the existing "Couldn't open"); an accepted one is signed
// byte for byte.
//
// Recorder: EVERY request under /storage/v1/ is noted, except the page's own
// batch sign of the Day 1 photos (matched by its exact path and body: the
// page's client's fifteen paths, M26 · W5 · REVIEW_W3 F3), so a
// request the parse lifts or climbs out of `/object/sign/progress-photos/`
// cannot pass unseen (REVIEW_TIDY3 T-1's lesson).
// MOCKED: the network (support/two_coach_postgrest.dart).

const _client = 'cl-x';
const _signPrefix = '/storage/v1/object/sign/progress-photos/';
const _batch = '/storage/v1/object/sign/progress-photos';

/// The page's batch sign body paths: its Day 1 photo candidates.
List<String> _dayOne(String clientId) => [
      for (final side in ['front', 'side', 'back'])
        for (final ext in ['jpg', 'jpeg', 'png', 'heic', 'webp'])
          '$clientId/$side.$ext',
    ];

class _SeeingServer extends TwoCoachPostgrest {
  /// Every storage request but the page's own batch sign.
  final storage = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final path = request.url.path;
    if (path.startsWith('/storage/v1/') && !_isOwnBatchSign(request)) {
      storage.add(request.url);
    }
    return super.send(request);
  }

  bool _isOwnBatchSign(http.BaseRequest r) {
    if (r.method != 'POST' || r.url.path != _batch || r is! http.Request) {
      return false;
    }
    final body = jsonDecode(r.body);
    if (body is! Map || body['paths'] is! List) return false;
    final paths = (body['paths'] as List).cast<String>();
    // M26 · W5 · REVIEW_W3 F3: the page's own client, not the first id the
    // body names: a batch sign of ANOTHER client's Day 1 paths is noted.
    return listEquals(paths, _dayOne(_client));
  }
}

String _show(String s) => s.replaceAll('\n', r'\n').replaceAll('\t', r'\t');

void main() {
  late _SeeingServer server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _SeeingServer();
    await initTwoMemberSupabase(server);
  });

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ok(), isTrue, reason: 'never: $what');
  }

  setUp(() async {
    server.reset();
    server.storage.clear();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await until(() => c.read(currentUserProvider)?.id == memberA, 'A');
    await pumpEventQueue();
    server.seed('user_profiles', memberA, [
      {'id': _client, 'first_name': 'Xena'},
    ]);
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  /// One log row naming [path]; the raw path is there to sign.
  void row(String path) {
    server.seed('progress_photo_logs', memberA, [
      {
        'id': 'ph-1',
        'user_id': _client,
        'storage_path': path,
        'logged_at': '2026-11-01T10:00:00Z',
      }
    ]);
    server.photos.add(path);
  }

  Future<Map<String, dynamic>> photo() async {
    final p = clientDetailProvider(_client);
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is! AsyncLoading, 'the page');
    return (c.read(p).requireValue['progress_photos'] as List)
        .cast<Map<String, dynamic>>()
        .single;
  }

  Future<void> expectAccepted(String path) async {
    row(path);
    final ph = await photo();
    expect([for (final u in server.storage) u.path], ['$_signPrefix$path'],
        reason: 'signed once, byte for byte');
    expect(ph['url'], isNotNull);
    expect(ph.containsKey(clientPhotoSignFailed), isFalse);
    expect(reported, isEmpty);
  }

  Future<void> expectRefused(String path) async {
    row(path);
    final ph = await photo();
    expect([for (final u in server.storage) u.path], isEmpty,
        reason: 'no storage request but the Day 1 batch');
    expect(ph['url'], isNull);
    expect(ph[clientPhotoSignFailed], isTrue);
  }

  group('client page: a segment after the client folder', () {
    for (final seg in acceptedSegments) {
      test('accepted as the file: ${_show(seg)}', () async {
        await expectAccepted('$_client/$seg');
      });
      test('accepted as a folder: ${_show(seg)}', () async {
        await expectAccepted('$_client/$seg/front.jpg');
      });
    }
    refusedSegments.forEach((name, seg) {
      test('refused as the file ($name): ${_show(seg)}', () async {
        await expectRefused('$_client/$seg');
      });
      test('refused as a folder ($name): ${_show(seg)}', () async {
        await expectRefused('$_client/$seg/front.jpg');
      });
    });
  });

  group('client page: path shape (stays local)', () {
    test('leading slash: refused', () async {
      await expectRefused('/$_client/front.jpg');
    });
    test('trailing slash: refused', () async {
      await expectRefused('$_client/front.jpg/');
    });
    test('the folder alone (one segment): refused', () async {
      await expectRefused(_client);
    });
    test('any depth inside the folder: accepted', () async {
      await expectAccepted('$_client/a/b/c/front.jpg');
    });
    test("another client's folder: refused", () async {
      await expectRefused('cl-y/front.jpg');
    });
  });
}
