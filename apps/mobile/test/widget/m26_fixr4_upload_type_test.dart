import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_business_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/pump_until.dart';

// Mission 26 · FIXR4 · R4N-2: a transformation photo whose name ends in
// something that cannot be written in a content type (`after.jpg (1)`,
// `Screenshot at 10.30.15 PM`, `photo.`) threw before any request: the coach
// could not add that file at all.
//
// Such an end now goes up as image/jpeg. The object key is as before.
//
// MOCKED: as m26_follow3_upload_key_path_test.dart.
// HOW TO SEE IT FAIL: coach_business_screen.dart from
// cplus-run/mission26/impl/FIXR4/before/ (logs/FF_all.log).

const _a = 'c0ac0000-0000-4000-8000-0000000f04e2';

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

void main() {
  final server = _Server()..reset();
  final failures = <AppFailure>[];
  late Directory tmp;
  late String picked;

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
      tmp = Directory.systemTemp.createTempSync('m26_fixr4');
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

    // (picked name, the key's end as before, the type sent)
    for (final (name, end, type) in const [
      ('after.jpg (1)', 'jpg (1)', 'image/jpeg'),
      ('Screenshot at 10.30.15 PM', '15 pm', 'image/jpeg'),
      ('photo.', '', 'image/jpeg'),
      ('scan.a(b)', 'a(b)', 'image/jpeg'),
      ('shot.a:b', 'a:b', 'image/jpeg'),
      // Controls: an end that is a type is sent as it was.
      ('shot.j^g', 'j^g', 'image/j^g'),
      ('shot.gif', 'gif', 'image/gif'),
      ('shot.svg+xml', 'svg+xml', 'image/svg+xml'),
      ('shot.x-icon', 'x-icon', 'image/x-icon'),
      ('shot.PNG', 'png', 'image/png'),
    ]) {
      testWidgets('a photo named "$name" goes up as $type, key unchanged',
          (t) async {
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
            reason: 'THE defect (R4N-2): nothing was sent');
        final (url, sent) = server.uploads.single;
        expect(sent, type);
        expect(
            Uri.decodeComponent(url.path),
            matches(RegExp('^/storage/v1/object/coach-media/'
                'coach-transformations/$_a/'
                r'\d+\.'
                '${RegExp.escape(end)}\$')));
        expect(find.text('Photo added'), findsOneWidget);
        expect(failures, isEmpty);
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 5));
      });
    }
  });
}
