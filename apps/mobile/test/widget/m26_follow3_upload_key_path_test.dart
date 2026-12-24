import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/storage_path_segment.dart';
import 'package:circle_fitness/features/coach/presentation/coach_business_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/pump_until.dart';

// Mission 26 · FOLLOW3 · M26-W3R-F1: Business Profile's transformation photo
// was stored under `coach-transformations/<coach>/<ms>.<the picked name's
// end>`, as an upsert, and storage_client builds the request with `Uri.parse`.
// An end holding `\` with `%2e%2e` named another folder (another coach's);
// `#`, `?` cut the key; `%` rewrote it.
//
// An end holding one of `\ / % # ?` now goes up as `.jpg` (what a name with no
// end already gets). Every other end is kept, so the pinned keys `.j^g` and
// `%5E` (the S5 tests, m25_w45b_a3) are unchanged. Which files may be picked
// is unchanged.
//
// The pure part checks the rule against storage_client's own URL for every
// code point, so that no character outside the five can move or cut a key.
//
// MOCKED: a signed-in Supabase (as m25_w45b_a3 seeds it); image_picker
// answered at its platform channel with a real temporary file.
// HOW TO SEE IT FAIL: coach_business_screen.dart from
// cplus-run/mission26/impl/FOLLOW3/before/ (logs/I1_before.log).

const _a = 'c0ac0000-0000-4000-8000-0000000f0133';

class _Server extends http.BaseClient {
  final row = <String, Object?>{};

  /// Each storage upload: its URL and the file part's content type.
  final uploads = <(Uri, String)>[];

  void reset() {
    row
      ..clear()
      ..addAll({
        'id': _a,
        'bio': 'Alpha bio',
        'tagline': 'Alpha tagline',
        'pricing_monthly': 175,
        'years_experience': 5,
        'specialties': ['HIIT'],
        'certifications': ['NASM-CPT'],
        'transformation_photo_urls': <String>[],
        'rating_avg': 4.5,
      });
    uploads.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    final path = u.path;
    if (path.startsWith('/auth/v1/')) {
      return http.StreamedResponse(const Stream.empty(), 204, request: request);
    }
    if (path.startsWith('/storage/v1/') && request is http.MultipartRequest) {
      uploads.add((u, request.files.single.contentType.mimeType));
      return _json({'Key': 'coach-media/x'}, 200, request);
    }
    if (request.method == 'PATCH') {
      final body = await request.finalize().bytesToString();
      row.addAll(jsonDecode(body) as Map<String, Object?>);
      return _json([
        {'id': _a}
      ], 200, request);
    }
    if (path.endsWith('/user_profiles')) return _json(row, 200, request);
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _session(String uid) {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  final jwt = '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
  return jsonEncode({
    'access_token': jwt,
    'token_type': 'bearer',
    'expires_in': 315360000,
    'expires_at': exp,
    'refresh_token': 'test-refresh-$uid',
    'user': {
      'id': uid,
      'app_metadata': {},
      'user_metadata': {},
      'aud': 'authenticated',
      'created_at': '2026-01-01T00:00:00Z',
    },
  });
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => _session(_a);
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

/// Records each upload's URL and answers it.
class _Recorder extends http.BaseClient {
  final urls = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    urls.add(request.url);
    return http.StreamedResponse(
        Stream.value(utf8.encode('{"Key":"coach-media/x"}')), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

/// The key the screen builds, up to the picked end.
const _stem = 'coach-transformations/u1/1712345678901.';

/// The five characters the rule refuses.
const _five = [r'\', '/', '%', '#', '?'];

/// For each of them, an end holding it and none of the other four that does
/// not name the one file built in the coach's folder: the proof that it is
/// needed.
const _needed = {
  r'\': r'a\b',
  '/': 'a/b',
  '%': '%41',
  '#': 'a#b',
  '?': 'a?b',
};

/// Whether the server receives [key] under [route], whole and unchanged.
bool _asGiven(Uri url, String route, String key) =>
    !url.hasQuery &&
    !url.hasFragment &&
    Uri.decodeComponent(url.path) == '$route$key';

bool _surrogate(int c) => c >= 0xD800 && c <= 0xDFFF;

int _folders(String path) => '/'.allMatches(path).length;

/// [end] after [_stem], checked against storage_client's public URL (the same
/// `Uri.parse` of the same string as its upload). Null when it is as given.
String? _moved(StorageFileApi bucket, String end) {
  final key = '$_stem$end';
  const route = '/storage/v1/object/public/coach-media/';
  try {
    final url = Uri.parse(bucket.getPublicUrl(key));
    return _asGiven(url, route, key) ? null : '$url';
  } on FormatException catch (e) {
    return '$e';
  }
}

void main() {
  final server = _Server()..reset();
  final failures = <AppFailure>[];
  late Directory tmp;
  late String picked;

  group('the rule, against storage_client', () {
    final bucket = SupabaseStorageClient(
            'http://127.0.0.1:1/storage/v1', const <String, String>{})
        .from('coach-media');

    test('each of the five changes what an upload names', () {
      expect(_needed.keys, _five);
      final depth = _folders('/storage/v1/object/public/coach-media/${_stem}x');
      for (final MapEntry(key: char, value: end) in _needed.entries) {
        expect([
          for (final c in _five)
            if (end.contains(c)) c
        ], [
          char
        ], reason: 'premise: only this one');
        expect(changesUploadPath(end), isTrue, reason: char);
        final url = Uri.parse(bucket.getPublicUrl('$_stem$end'));
        expect(
            _moved(bucket, end) != null || _folders(url.path) != depth, isTrue,
            reason: '$char is needed: $url');
      }
    });

    test('no other code point changes it, alone or beside others', () {
      final bad = <String>[];
      var checked = 0;
      final depth = _folders('/storage/v1/object/public/coach-media/${_stem}x');
      for (var c = 0; c <= 0x10FFFF; c++) {
        final ch = String.fromCharCode(c);
        if (_five.contains(ch)) continue;
        expect(changesUploadPath(ch), isFalse,
            reason: 'U+${c.toRadixString(16)}');
        // Every place in an end for the low planes; one for the rest.
        final ends = c <= 0x2FFF
            ? [ch, 'a$ch', '${ch}a', '$ch$ch', '2e$ch$ch' 'x']
            : ['a${ch}b'];
        for (final end in ends) {
          checked++;
          if (_surrogate(c)) {
            // A lone surrogate is encoded as U+FFFD: it cannot decode back,
            // and must still be one object of the same folder.
            final url = Uri.parse(bucket.getPublicUrl('$_stem$end'));
            if (url.hasQuery ||
                url.hasFragment ||
                _folders(url.path) != depth) {
              bad.add('U+${c.toRadixString(16)}');
            }
            continue;
          }
          final moved = _moved(bucket, end);
          if (moved != null) bad.add('U+${c.toRadixString(16)} $moved');
        }
        if (bad.length > 5) break;
      }
      expect(bad, isEmpty);
      expect(checked, greaterThan(0x10FFFF), reason: 'premise: all of them');
    });

    test('the upload itself sends the key as given', () async {
      final recorder = _Recorder();
      final uploads = SupabaseStorageClient(
              'http://127.0.0.1:1/storage/v1', const <String, String>{},
              httpClient: recorder)
          .from('coach-media');
      final chars = [
        for (var c = 0; c <= 0x2FF; c++) String.fromCharCode(c),
        // Separators, dots and slashes look-alikes, and the BOM.
        for (final c in [
          0x2024,
          0x2028,
          0x2029,
          0x2044,
          0x2215,
          0x29F8,
          0x3000,
          0x3002,
          0xFE68,
          0xFEFF,
          0xFF03,
          0xFF05,
          0xFF0E,
          0xFF0F,
          0xFF1F,
          0xFF3C,
        ])
          String.fromCharCode(c),
      ].where((ch) => !_five.contains(ch)).toList();
      final ends = [
        for (final ch in chars) 'a${ch}b',
        'j^g',
        '',
      ];
      for (final end in ends) {
        await uploads.uploadBinary('$_stem$end', Uint8List.fromList(const [1]),
            fileOptions:
                const FileOptions(contentType: 'image/jpeg', upsert: true));
      }
      expect(recorder.urls.length, ends.length);
      expect([
        for (var i = 0; i < ends.length; i++)
          if (!_asGiven(recorder.urls[i], '/storage/v1/object/coach-media/',
              '$_stem${ends[i]}'))
            '${jsonEncode(ends[i])} ${recorder.urls[i]}'
      ], isEmpty);
    });
  });

  group('Business Profile, Add Photo', () {
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await Supabase.initialize(
        url: 'http://127.0.0.1:1',
        publishableKey: 'test-publishable-key',
        httpClient: server,
        authOptions: FlutterAuthClientOptions(
          localStorage: _SeededSession(),
          pkceAsyncStorage: _MemoryStore(),
          detectSessionInUri: false,
        ),
        debug: false,
      );
      tmp = Directory.systemTemp.createTempSync('m26_follow3');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/image_picker'),
              (call) async => picked);
    });
    tearDownAll(() => tmp.deleteSync(recursive: true));

    setUp(() async {
      server.reset();
      failures.clear();
      setFailureSink(failures.add);
      await Supabase.instance.client.auth.recoverSession(_session(_a));
    });
    tearDown(resetFailureSink);

    void takeImageLoadFailure(WidgetTester t) {
      final e = t.takeException();
      if (e != null && e is! NetworkImageLoadException) throw e;
    }

    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 8; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 100));
        takeImageLoadFailure(t);
      }
    }

    // A name's end, as the screen takes it: what follows its last dot. ('/'
    // cannot be in a file's own name.)
    for (final (what, name) in const [
      (
        r'`\` and `%2e%2e`, another coach folder',
        r'shot.x\%2e%2e\%2e%2e\c0ac-other\y'
      ),
      (r'`\` alone', r'shot.a\b'),
      ('`%`, an escape', 'shot.%41'),
      ('a trailing `%`', 'shot.100%'),
      ('`%2f`, a separator once decoded', 'shot.x%2f%2e%2e%2fy'),
      ('`#`, a cut key', 'shot.a#b'),
      ('`?`, a cut key', 'shot.a?b'),
    ]) {
      testWidgets(
          'THE defect: an end with $what goes up as .jpg in the '
          "coach's own folder", (t) async {
        picked = (File('${tmp.path}/$name')
              ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]))
            .path;
        t.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(1000, 2400);
        addTearDown(t.view.reset);
        await t.pumpWidget(const MaterialApp(home: CoachBusinessScreen()));
        await settle(t);
        expect(find.text('Alpha bio'), findsOneWidget, reason: 'premise');
        await t.tap(find.text('Add Photo'));
        await pumpUntil(t, () {
          takeImageLoadFailure(t);
          return find.byType(SnackBar).evaluate().isNotEmpty;
        }, what: 'the Add Photo outcome');
        await settle(t);

        expect(server.uploads, hasLength(1),
            reason: 'THE defect: nothing was sent');
        final (url, type) = server.uploads.single;
        expect(url.hasQuery, isFalse);
        expect(url.hasFragment, isFalse);
        expect(
            Uri.decodeComponent(url.path),
            matches(RegExp('^/storage/v1/object/coach-media/'
                'coach-transformations/$_a/'
                r'\d+\.jpg$')),
            reason: 'THE defect: the picked end changed the object named');
        expect(type, 'image/jpeg');
        // The stored address is that object's.
        final key = Uri.decodeComponent(url.path)
            .substring('/storage/v1/object/coach-media/'.length);
        expect(server.row['transformation_photo_urls'], [
          Supabase.instance.client.storage.from('coach-media').getPublicUrl(key)
        ]);
        expect(find.text('Photo added'), findsOneWidget);
        expect(failures, isEmpty);
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 5));
      });
    }
  });
}
