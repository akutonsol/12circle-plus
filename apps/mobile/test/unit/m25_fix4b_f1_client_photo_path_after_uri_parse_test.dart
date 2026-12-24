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

// Mission 25 · FIX4b · F1 (REVIEW_FIX4 F1, P2): FIX4's SEC-02 rule
// (`_inClientFolder`, coach_ecosystem_provider.dart) checked the RAW path
// string, but the request goes out after Dart has normalised the URL.
//
// storage_client 2.5.6 signs one object at `'$url/object/sign/$bucket/$path'`
// (storage_file_api.dart:362) and sends it through `Uri.parse`
// (fetch.dart:81). For such a URL Dart decodes `%2e` to `.`, turns `\` into
// `/`, and only then removes dot segments. So a client's own log row naming
// `<X>/%2e%2e/<Y>/front.jpg` or `<X>/..\<Y>\front.jpg` passed the check and
// had the coach's device sign Y's photo, shown on X's page as X's.
//
// Now every segment of the path must be made of characters a URL parse
// leaves exactly as they are (letters, digits, `_`, `-`, `.`), and must not
// start with `.`; the first segment must be the client's id. Such a path is
// sent byte for byte, so the object signed is the path checked. The app's
// only writer (Body Progress, `<uid>/gallery_<ms>.<jpg|jpeg|png|heic|webp>`)
// and the older nested own-folder shape (`<uid>/2026-01/front.jpg`) pass.
// A refused row is not signed: the existing "Couldn't open" state (it is
// marked as a failed signature), recorded once per load without the path.
// No new text.
//
// Proof, both levels:
// - the URL storage_client builds, parsed as it parses it: every accepted
//   path comes out byte for byte, under the client's folder; each attack
//   string comes out somewhere else;
// - the provider with the real storage_client: the request the fake server
//   SEES (after the parse) is checked, not the string the row holds.
//
// Harness: m25_fix4_sec02_client_photo_path_in_client_folder_test's (two
// coaches on one fake, support/two_coach_postgrest.dart), plus a wrapper
// that notes the path of every single-object sign request. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission25/impl/FIX4b/before/ (logs/F1_before.log).

const _client = 'cl-x';
const _other = 'cl-y';
const _mixed = 'A1b2C3d4-E5f6-4a7b-8c9d-0E1f2A3b4C5d';
const _uuid = '3a1b2c3d-4e5f-4a6b-9c8d-0e1f2a3b4c5d';
const _origin = 'clientDetailProvider.photoOutsideClientFolder';
const _signPrefix = '/storage/v1/object/sign/progress-photos/';

/// Every bucket's single-object signs start here (M25 · TIDY3, REVIEW_FIX4b
/// R-1).
const _signs = '/storage/v1/object/sign/';

/// The path of the URL storage_client sends a single sign to, after the
/// `Uri.parse` it goes through.
Uri _parsed(String path) =>
    Uri.parse('https://project.supabase.co$_signPrefix$path');

/// The real stored shapes: the app's writer, each extension it writes, and
/// the older nested shape in the client's own folder.
const _accepted = <(String, String)>[
  (_client, '$_client/gallery_1702000000000.jpg'),
  (_client, '$_client/gallery_1702000000001.jpeg'),
  (_client, '$_client/gallery_1702000000002.png'),
  (_client, '$_client/gallery_1702000000003.heic'),
  (_client, '$_client/gallery_1702000000004.webp'),
  (_client, '$_client/2026-01/front.jpg'),
  (_uuid, '$_uuid/gallery_1702000000000.jpg'),
  (_mixed, '$_mixed/gallery_1702000000000.jpg'),
];

/// Attack strings that a URL parse moves into ANOTHER client's folder.
const _escapes = <String>[
  '$_client/%2e%2e/$_other/front.jpg',
  '$_client/%2E%2E/$_other/front.jpg',
  '$_client/.%2e/$_other/front.jpg',
  '$_client/%2e./$_other/front.jpg',
  '$_client/..\\$_other\\front.jpg',
  '$_client/x\\..\\..\\$_other\\front.jpg',
];

/// M25 · TIDY3 (REVIEW_FIX4b R-1): an attack string that a URL parse moves
/// out of the progress-photos bucket altogether, into coach-media.
const _leavesBucket = '$_client/%2e%2e/%2e%2e/coach-media/front.jpg';

/// M26 · W3 · REVIEW_TIDY3 T-1: an attack string that a URL parse LIFTS out
/// of the bucket to `/object/sign/front.jpg` (one segment after `sign/`: the
/// old recorder took it for a batch sign and dropped it), and one that
/// CLIMBS above `/object/sign/` to `/object/progress-photos/<Y>/front.jpg`,
/// storage-api's upload route (the old recorder never saw it).
const _liftedOutOfBucket = '$_client/%2e%2e/%2e%2e/front.jpg';
const _climbsAboveSign =
    '$_client/%2e%2e/%2e%2e/%2e%2e/progress-photos/$_other/front.jpg';

/// Refused too: encoded `/` and `\` (the server decodes them), case and
/// encoding look-alikes of the folder, and characters a parse encodes,
/// cuts at or that are not a plain name (`?`, `#`, `;`, non-ASCII, tab,
/// newline, space).
const _alsoRefused = <(String, String)>[
  (_client, '$_client/..%2f$_other%2ffront.jpg'),
  (_client, '$_client/..%5c$_other%5cfront.jpg'),
  (_client, '$_client\\..\\$_other\\front.jpg'),
  (_client, 'CL-X/gallery_1.jpg'),
  (_client, '%63l-x/gallery_1.jpg'),
  (_mixed, 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d/gallery_1.jpg'),
  (_client, '$_client/gallery_1.jpg?x=1'),
  (_client, '$_client/a?/../../$_other/front.jpg'),
  (_client, '$_client/gallery#1.jpg'),
  (_client, '$_client/gallery;1.jpg'),
  (_client, '$_client/gällery_1.jpg'),
  (_client, '$_client/gallery\t1.jpg'),
  (_client, '$_client/gallery\n1.jpg'),
  (_client, '$_client/gallery 1.jpg'),
  (_client, '$_client/.hidden.jpg'),
];

/// Notes the path of every single-object sign request as the server sees
/// it: after storage_client's `Uri.parse`. In ANY bucket (M25 · TIDY3,
/// REVIEW_FIX4b R-1: only progress-photos' were noted, so a sign that left
/// the bucket would not have been seen).
///
/// M26 · W3 · REVIEW_TIDY3 T-1: EVERY request under `/storage/v1/` is noted,
/// whatever its route, except the page's own batch sign of the Day 1 photos
/// (matched by its exact path and body). It skipped any `…/sign/<one
/// segment>` as a batch sign, so a sign lifted to `/object/sign/front.jpg`
/// was dropped, and it never saw a request climbed above `/object/sign/`.
class _SeeingServer extends TwoCoachPostgrest {
  final signed = <Uri>[];

  /// M26 · W5 · REVIEW_W3 F3: the client whose page is open; only ITS Day 1
  /// batch sign is the page's own.
  String? page;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final path = request.url.path;
    if (path.startsWith('/storage/v1/') && !_isOwnBatchSign(request)) {
      signed.add(request.url);
    }
    return super.send(request);
  }

  /// The page's one batch sign: `POST …/object/sign/progress-photos` naming
  /// exactly the client's fifteen Day 1 candidates.
  ///
  /// M26 · W5 · REVIEW_W3 F3: the client of the page that is open ([page]),
  /// not the first id the body names: a batch sign of ANOTHER client's
  /// fifteen Day 1 paths (a cross-client read) was dropped as the page's own.
  bool _isOwnBatchSign(http.BaseRequest r) {
    if (r.method != 'POST' ||
        r.url.path != '/storage/v1/object/sign/progress-photos' ||
        r is! http.Request) {
      return false;
    }
    final body = jsonDecode(r.body);
    if (body is! Map || body['paths'] is! List) return false;
    final paths = (body['paths'] as List).cast<String>();
    final id = page;
    if (paths.isEmpty || id == null) return false;
    return listEquals(paths, [
      for (final side in ['front', 'side', 'back'])
        for (final ext in ['jpg', 'jpeg', 'png', 'heic', 'webp'])
          '$id/$side.$ext',
    ]);
  }
}

void main() {
  group('the URL storage_client builds, parsed as it parses it', () {
    test('every accepted path is sent byte for byte, under the client folder',
        () {
      for (final (id, p) in _accepted) {
        final u = _parsed(p);
        expect(u.path, '$_signPrefix$p', reason: p);
        expect(u.pathSegments.sublist(5), p.split('/'), reason: p);
        expect(u.pathSegments[5], id, reason: p);
      }
    });

    test('premise: each attack string is sent for ANOTHER client\'s folder',
        () {
      for (final p in _escapes) {
        expect(_parsed(p).pathSegments.sublist(5), [_other, 'front.jpg'],
            reason: p);
      }
    });

    test('premise: this attack string is sent for ANOTHER bucket', () {
      expect(_parsed(_leavesBucket).path, '${_signs}coach-media/front.jpg');
    });

    test(
        'premise (T-1): this attack string is lifted to /object/sign/front.jpg',
        () {
      expect(_parsed(_liftedOutOfBucket).path, '${_signs}front.jpg');
    });

    test('premise (T-1): this attack string climbs to the upload route', () {
      expect(_parsed(_climbsAboveSign).path,
          '/storage/v1/object/progress-photos/$_other/front.jpg');
    });
  });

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
    server.signed.clear();
    server.page = null;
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
      {'id': _uuid, 'first_name': 'Uma'},
      {'id': _mixed, 'first_name': 'Mia'},
    ]);
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  /// One log row naming [path]; every object the raw path or its parsed
  /// form could reach is there to sign (so a sign that is asked for lands).
  void row(String clientId, String path) {
    server.seed('progress_photo_logs', memberA, [
      {
        'id': 'ph-1',
        'user_id': clientId,
        'storage_path': path,
        'logged_at': '2026-11-01T10:00:00Z',
      }
    ]);
    server.photos
      ..add(path)
      ..add(_parsed(path).path.substring(_signPrefix.length))
      ..add('$_other/front.jpg');
  }

  Future<Map<String, dynamic>> photoOf(String clientId) async {
    server.page = clientId; // M26 · W5 · REVIEW_W3 F3
    final p = clientDetailProvider(clientId);
    c.read(openClientPagesProvider).opened(clientId, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is! AsyncLoading, 'the page');
    return (c.read(p).requireValue['progress_photos'] as List)
        .cast<Map<String, dynamic>>()
        .single;
  }

  Iterable<AppFailure> refusals() => reported.where((f) => f.origin == _origin);

  for (final (id, p) in _accepted) {
    test('accepted, and what goes out is the path itself: $p', () async {
      row(id, p);
      final photo = await photoOf(id);
      expect(server.signed, hasLength(1), reason: 'signed once');
      final sent = server.signed.single;
      expect(sent.path, '$_signPrefix$p', reason: 'not rewritten by the parse');
      expect(sent.pathSegments.sublist(5), p.split('/'));
      expect(sent.pathSegments[5], id, reason: "in the client's own folder");
      expect(photo['url'], isNotNull);
      expect(photo.containsKey(clientPhotoSignFailed), isFalse);
      expect(reported, isEmpty);
    });
  }

  for (final p in _escapes) {
    test("THE defect: refused, not signed for another client's folder: $p",
        () async {
      row(_client, p);
      final photo = await photoOf(_client);
      expect(
          [for (final u in server.signed) u.path.substring(_signPrefix.length)],
          isEmpty,
          reason: "THE defect: the coach's device signed "
              '${_parsed(p).path.substring(_signPrefix.length)} for this '
              'page');
      expect(photo['url'], isNull,
          reason: "THE defect: Y's photo shown as X's progress photo");
      expect(photo[clientPhotoSignFailed], isTrue,
          reason: 'the existing "Couldn\'t open" state (M23-NF-08)');
      expect(refusals(), hasLength(1), reason: 'recorded once per load');
      expect(refusals().single.error.toString(), isNot(contains(_other)),
          reason: 'never the path');
    });
  }

  test(
      'refused, and nothing is signed in any bucket: a path that leaves '
      'progress-photos (REVIEW_FIX4b R-1)', () async {
    row(_client, _leavesBucket);
    final photo = await photoOf(_client);
    expect([for (final u in server.signed) u.path], isEmpty,
        reason: "the coach's device signed "
            '${_parsed(_leavesBucket).path} for this page');
    expect(photo['url'], isNull);
    expect(photo[clientPhotoSignFailed], isTrue);
    expect(refusals(), hasLength(1));
  });

  // M26 · W3 · REVIEW_TIDY3 T-1: the two shapes the old recorder could not
  // see. Every object either could reach is there to sign.
  for (final p in [_liftedOutOfBucket, _climbsAboveSign]) {
    test('refused, and no storage request at all: $p (REVIEW_TIDY3 T-1)',
        () async {
      server.seed('progress_photo_logs', memberA, [
        {
          'id': 'ph-1',
          'user_id': _client,
          'storage_path': p,
          'logged_at': '2026-11-01T10:00:00Z',
        }
      ]);
      server.photos
        ..add(p)
        ..add('front.jpg')
        ..add('$_other/front.jpg');
      final photo = await photoOf(_client);
      expect([for (final u in server.signed) u.path], isEmpty,
          reason: "the coach's device sent ${_parsed(p).path} for this page");
      expect(photo['url'], isNull);
      expect(photo[clientPhotoSignFailed], isTrue);
      expect(refusals(), hasLength(1));
    });
  }

  for (final (id, p) in _alsoRefused) {
    final name = p.replaceAll('\t', r'\t').replaceAll('\n', r'\n');
    test('refused, not signed: $name', () async {
      row(id, p);
      final photo = await photoOf(id);
      expect([
        for (final u in server.signed) u.path.substring(_signPrefix.length)
      ], isEmpty, reason: 'not asked for');
      expect(photo['url'], isNull);
      expect(photo[clientPhotoSignFailed], isTrue);
      expect(refusals(), hasLength(1));
    });
  }
}
