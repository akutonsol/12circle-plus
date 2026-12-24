import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · CN-7 · Progress → Photos → Add Photo: the stored file.
//
// The gallery upload took its extension from `file.path.split('.')`:
//  * a picked file whose path has no extension (on web the path is a
//    `blob:` URL) made the path itself the "extension": the type became
//    `image/<the path>`, which does not parse, and the photo was not stored
//    at all (the name would have been `<uid>/gallery_<ts>.<the path>`);
//  * the MIME type was `image/<ext>`, so a .jpg went up as `image/jpg`, which
//    is not a type (`image/jpeg` is).
// The baseline upload on the same screen already did this right
// (`_baselineExt`: the file's name, then its MIME type, else jpg; and a MIME
// map). The gallery now uses the same two.
//
// MOCKED: a fake PostgREST/Storage server; image_picker answered at its
// platform channel (the FakeImagePicker pattern) with files named here.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission17/before_copies/cn7/ (failfirst/m17_cn7_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017c7';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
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

class _Upload {
  _Upload(this.path, this.contentType);
  final String path;
  final String? contentType;
}

class _Server extends http.BaseClient {
  final uploads = <_Upload>[];
  final logged = <Object?>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    const object = '/storage/v1/object/';
    if (path.startsWith(object) &&
        request.method == 'POST' &&
        !path.startsWith('${object}sign/') &&
        !path.startsWith('${object}list/')) {
      // storage_client sends the file as a multipart part with its type.
      uploads.add(_Upload(
          Uri.decodeFull(path.substring('${object}progress-photos/'.length)),
          request is http.MultipartRequest
              ? request.files.single.contentType.mimeType
              : null));
      return _json({'Key': 'k'}, request);
    }
    // M23 R2 · E-19: the baselines are signed in ONE request
    // (`createSignedUrlsResult`): a POST to `sign/progress-photos` naming the
    // paths, answered as the storage API answers it, one entry per path, by
    // the same rule as one sign below.
    if (path == '/storage/v1/object/sign/progress-photos') {
      final paths =
          ((jsonDecode((request as http.Request).body) as Map)['paths'] as List)
              .cast<String>();
      return _json([
        for (final p in paths)
          {
            'path': p,
            'signedURL': null,
            'error':
                storageObjectMissingError,
          },
      ], request);
    }
    if (path.startsWith(object)) {
      return _json(
          {'statusCode': '404', 'error': 'not_found', 'message': 'no'}, request,
          status: 400);
    }
    if (path.endsWith('/progress_photo_logs') && request.method == 'POST') {
      logged.add(jsonDecode((request as http.Request).body));
      return _json([], request, status: 201);
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    return _json(single ? {'weight_kg': 70.0} : [], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r,
          {int status = 200}) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _server = _Server();
late Directory _tmp;

/// image_picker's answer: the file at [name] in a temporary folder.
String? _picked;

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _tmp = Directory.systemTemp.createTempSync('m17cn7_');
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'),
            (call) async => _picked);
  });
  tearDownAll(() => _tmp.deleteSync(recursive: true));

  setUp(() {
    _server
      ..uploads.clear()
      ..logged.clear();
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Picks a file named [name] from the gallery on Photos → Add Photo; the
  /// upload, if one was sent.
  Future<_Upload?> addPhoto(WidgetTester t, String name) async {
    final file = File('${_tmp.path}/$name')
      ..writeAsBytesSync(base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhf'
          'DwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    _picked = file.path;
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
    await t.tap(find.text('Photos').first);
    await settle(t);
    await t.tap(find.text('Add Photo'));
    await settle(t);
    await t.tap(find.text('Choose from Gallery'));
    await settle(t);
    expect(_server.uploads.length, lessThanOrEqualTo(1));
    return _server.uploads.isEmpty ? null : _server.uploads.single;
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('a .jpg goes up as image/jpeg, not image/jpg', (t) async {
    final up = (await addPhoto(t, 'IMG_0001.jpg'))!;
    expect(up.contentType, startsWith('image/jpeg'),
        reason: 'THE defect: image/jpg is not a MIME type');
    expect(up.path, matches(RegExp('^$_uid/gallery_\\d+\\.jpg\$')));
    await close(t);
  });

  testWidgets('a path without an extension is not put into the stored name',
      (t) async {
    final up = await addPhoto(t, 'scaled_photo');
    expect(up, isNotNull,
        reason: 'THE defect: the picked path became the "extension", '
            '"image/<the path>" is not a type, and the photo was not stored');
    expect(up!.path, matches(RegExp('^$_uid/gallery_\\d+\\.jpg\$')),
        reason: 'the picked path is not part of the name');
    expect(up.contentType, startsWith('image/jpeg'));
    expect((_server.logged.single as Map)['storage_path'], up.path,
        reason: 'the log names the file that was stored');
    await close(t);
  });

  testWidgets('control: a .png is stored as .png, image/png', (t) async {
    final up = (await addPhoto(t, 'shot.png'))!;
    expect(up.path, matches(RegExp('^$_uid/gallery_\\d+\\.png\$')));
    expect(up.contentType, startsWith('image/png'));
    await close(t);
  });

  testWidgets('control: a .HEIC is stored as .heic, image/heic', (t) async {
    final up = (await addPhoto(t, 'IMG_0002.HEIC'))!;
    expect(up.path, matches(RegExp('^$_uid/gallery_\\d+\\.heic\$')));
    expect(up.contentType, startsWith('image/heic'));
    await close(t);
  });
}
