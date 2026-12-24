import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M22 · E-01 (M21 area E). Progress → Photos → Progress Gallery: a logged
// photo row that is not one of the app's own gallery uploads (its
// storage_path has no `gallery_`, or it has none: the QA seed's rows,
// full_test_data.sql:594-607, and older app versions) was drawn with the
// member's CURRENT baseline photo for its side (front/side/back) — a photo
// taken on another day, or replaced since, shown under this row's date as if
// it were that day's photo.
//
// Each row now shows its own photo or nothing: a row whose photo the app
// cannot show says so ("This photo is no longer available.", the words the
// gallery already uses for a logged photo whose file is gone) with its date
// and label. Nothing is deleted, in storage or in the table; the baseline
// slots above the gallery are unchanged.
//
// MOCKED: a fake PostgREST/Storage server (the m19_visual_comparison_dates
// pattern). HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission22/before_copies/fix4_E01/.

const _uid = '00000000-0000-4000-8000-0000000e01a0';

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

/// Which baseline sides are in storage.
Set<String> _baselines = {};

/// Gallery files that are in storage.
Set<String> _files = {};
List<Map<String, Object?>> _photos = [];
final _signed = <String>[];

class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    // M23 R2 · E-19: the baselines are signed in ONE request
    // (`createSignedUrlsResult`): a POST to `sign/progress-photos` naming the
    // paths, answered as the storage API answers it, one entry per path.
    if (path == '/storage/v1/object/sign/progress-photos') {
      final paths =
          ((jsonDecode((request as http.Request).body) as Map)['paths'] as List)
              .cast<String>();
      _signed.addAll(paths);
      return _json([
        for (final p in paths)
          _files.any(p.endsWith) ||
                  _baselines.any((s) => p.endsWith('$_uid/$s.jpg'))
              ? {
                  'path': p,
                  'signedURL': '/object/sign/progress-photos/$p?token=t',
                  'error': null,
                }
              : {
                  'path': p,
                  'signedURL': null,
                  'error':
                      storageObjectMissingError,
                },
      ], 200, request);
    }
    if (path.contains('/storage/v1/object/sign/')) {
      final object = path.split('/object/sign/').last;
      _signed.add(object);
      final there = _files.any(object.endsWith) ||
          _baselines.any((s) => object.endsWith('$_uid/$s.jpg'));
      if (!there) {
        return _json({
          'statusCode': '404',
          'error': 'not_found',
          'message': 'Object not found'
        }, 400, request);
      }
      return _json({'signedURL': '/object/sign/$object?token=t'}, 200, request);
    }
    if (path.endsWith('/progress_photo_logs')) {
      return _json(_photos, 200, request);
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    return _json(single ? {'weight_kg': 80.0} : [], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

/// Noon of a local [day] of March 2026, as a UTC instant.
String _march(int day) => DateTime(2026, 3, day, 12).toUtc().toIso8601String();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Server(),
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    _baselines = {};
    _files = {};
    _photos = [];
    _signed.clear();
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  final gallery = find
      .byWidgetPredicate((w) => w.runtimeType.toString() == '_ProgressGallery');

  /// The network images drawn inside the gallery, by URL.
  List<String> galleryImages(WidgetTester t) => [
        for (final i in t.widgetList<Image>(
            find.descendant(of: gallery, matching: find.byType(Image))))
          if (i.image is NetworkImage) (i.image as NetworkImage).url,
      ];

  bool shows(WidgetTester t, String text) => find
      .descendant(of: gallery, matching: find.text(text))
      .evaluate()
      .isNotEmpty;

  Future<void> open(WidgetTester t, {bool list = false}) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
    await t.tap(find.text('Photos'));
    await settle(t);
    expect(gallery, findsOneWidget, reason: 'premise: the gallery is shown');
    if (list) {
      await t.tap(find.descendant(
          of: gallery, matching: find.byIcon(Icons.view_list_rounded)));
      await settle(t);
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  const missing = 'This photo is no longer available.';

  for (final list in [false, true]) {
    final view = list ? 'list' : 'grid';

    testWidgets(
        '$view: a seed row at the front baseline path does not show today\'s '
        'baseline under its own date', (t) async {
      _baselines = {'front'};
      _photos = [
        {
          'id': 'p1',
          'side': 'front',
          'storage_path': '$_uid/front.jpg',
          'logged_at': _march(2),
        },
      ];
      await open(t, list: list);
      expect(galleryImages(t).where((u) => u.contains('front.jpg')), isEmpty,
          reason: 'THE defect: the current front baseline was drawn as the '
              'Mar 2 photo');
      expect(shows(t, 'Mar 2, 2026'), isTrue, reason: 'the row is kept');
      expect(shows(t, 'Front photo'), isTrue);
      expect(shows(t, missing), isTrue,
          reason: 'and it says its photo cannot be shown');
      await close(t);
    });

    testWidgets('$view: a row with no path does not show a baseline either',
        (t) async {
      _baselines = {'back'};
      _photos = [
        {
          'id': 'p2',
          'side': 'back',
          'storage_path': null,
          'logged_at': _march(4)
        },
      ];
      await open(t, list: list);
      expect(galleryImages(t).where((u) => u.contains('back.jpg')), isEmpty,
          reason: 'THE defect: the current back baseline under Mar 4');
      expect(shows(t, 'Mar 4, 2026'), isTrue);
      expect(shows(t, missing), isTrue);
      await close(t);
    });
  }

  testWidgets(
      'the app\'s own gallery photos show themselves, beside a seed '
      'row that shows nothing', (t) async {
    _baselines = {'front', 'side', 'back'};
    _files = {'$_uid/gallery_1.jpg'};
    _photos = [
      {
        'id': 'g1',
        'side': 'gallery',
        'storage_path': '$_uid/gallery_1.jpg',
        'logged_at': _march(9),
      },
      {
        'id': 'p3',
        'side': 'side',
        'storage_path': '$_uid/side.jpg',
        'logged_at': _march(1),
      },
    ];
    await open(t);
    final urls = galleryImages(t);
    expect(urls, hasLength(1));
    expect(urls.single, contains('gallery_1.jpg'));
    expect(shows(t, 'Mar 9, 2026'), isTrue);
    expect(shows(t, 'Mar 1, 2026'), isTrue);
    expect(shows(t, missing), isTrue);
    expect(_signed.where((o) => o.endsWith('$_uid/side.jpg')), hasLength(1),
        reason: 'the baseline slot above reads its photo once, as before; '
            'the seed row asks for nothing');
    await close(t);
  });

  testWidgets('control: a gallery photo whose file is gone reads as before',
      (t) async {
    _photos = [
      {
        'id': 'g2',
        'side': 'gallery',
        'storage_path': '$_uid/gallery_2.jpg',
        'logged_at': _march(11),
      },
    ];
    await open(t);
    expect(galleryImages(t), isEmpty);
    expect(shows(t, 'Mar 11, 2026'), isTrue);
    expect(shows(t, missing), isTrue);
    await close(t);
  });
}
