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

// Mission 25 · W45b · A3 (REVIEW_W4 F3; PS-I4-17, the coach_business part,
// type only): Business Profile's transformation photo went up as
// `image/<the end of the picked name>`, so a .jpg was sent as `image/jpg`,
// which is not a MIME type.
//
// Now a known photo extension (jpg, jpeg, png, webp, heic) is sent as its real
// type (`photoMimeOf`, the shared photo rule). Anything else is sent exactly
// as before (`image/<ext>`), and the object's KEY is unchanged: the S5 tests in
// coach_business_edits_and_orphans_test.dart pick `after.j^g` to get the
// percent-encoded URL they are about, so the key half of PS-I4-17 stays open.
// GIF keeps `image/gif` (PS-X2-F3 is the owner's). Nothing visible changes.
//
// MOCKED: a signed-in Supabase (the session as
// coach_business_edits_and_orphans_test seeds it); image_picker answered at
// its platform channel with a real temporary file.
// HOW TO SEE IT FAIL: coach_business_screen.dart from
// cplus-run/mission25/impl/W45b/before/ (logs/A3_before.log).

const _a = 'c0ac0000-0000-4000-8000-0000000a3b45';

class _Server extends http.BaseClient {
  final row = <String, Object?>{};

  /// Each storage upload: its object name and the file part's content type.
  final uploads = <(String, String)>[];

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
    const object = '/storage/v1/object/coach-media/';
    if (path.startsWith(object) && request is http.MultipartRequest) {
      uploads.add((
        Uri.decodeComponent(path.substring(object.length)),
        request.files.single.contentType.mimeType,
      ));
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
    tmp = Directory.systemTemp.createTempSync('m25_w45b_a3');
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

  /// A shown transformation photo is a NetworkImage; flutter_test answers
  /// every HTTP request with 400, so its load fails. Only that is taken.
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

  /// Adds a photo picked under [name]: the object name and type sent.
  Future<(String, String)> add(WidgetTester t, String name) async {
    picked = (File('${tmp.path}/$name')
          ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]))
        .path;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: CoachBusinessScreen()));
    await settle(t);
    expect(find.text('Alpha bio'), findsOneWidget, reason: 'premise: shown');
    await t.tap(find.text('Add Photo'));
    await pumpUntil(t, () {
      takeImageLoadFailure(t);
      return find.byType(SnackBar).evaluate().isNotEmpty;
    }, what: 'the Add Photo outcome');
    await settle(t);
    expect(find.text('Photo added'), findsOneWidget, reason: 'premise: added');
    expect(failures, isEmpty, reason: 'premise');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
    return server.uploads.single;
  }

  testWidgets('a .jpg goes up as image/jpeg, its key unchanged', (t) async {
    final (key, type) = await add(t, 'after.jpg');
    expect(
        key, matches(RegExp(r'^coach-transformations/' + _a + r'/\d+\.jpg$')),
        reason: 'premise: the key is as before');
    expect(type, 'image/jpeg', reason: 'THE defect: image/jpg is no type');
  });

  for (final (name, ext, type) in const [
    ('after.JPEG', 'jpeg', 'image/jpeg'),
    ('after.png', 'png', 'image/png'),
    ('after.webp', 'webp', 'image/webp'),
    ('after.heic', 'heic', 'image/heic'),
  ]) {
    testWidgets('control: $name goes up as .$ext, $type (as before)',
        (t) async {
      final (key, sent) = await add(t, name);
      expect(key, endsWith('.$ext'));
      expect(sent, type);
    });
  }

  testWidgets(
      'status quo: any other extension keeps its key and image/<ext> '
      '(the S5 after.j^g premise; GIF pending PS-X2-F3)', (t) async {
    for (final (name, ext) in const [
      ('after.gif', 'gif'),
      ('after.j^g', 'j^g')
    ]) {
      server.uploads.clear();
      final (key, sent) = await add(t, name);
      expect(key, endsWith('.$ext'), reason: 'the key half is not changed');
      expect(sent, 'image/$ext', reason: 'as before');
    }
  });
}
