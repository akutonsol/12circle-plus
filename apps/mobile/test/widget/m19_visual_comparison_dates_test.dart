import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 19 · NP-10 · Measurements → Visual Comparison: the dates under the
// two photos.
//
//  * The first card is the front Start photo, but it was captioned with the
//    month of the first BODY MEASUREMENT ("Jun 2026" for a photo taken in
//    March). A Start photo has no logged row with a date (only gallery photos
//    are in progress_photo_logs), so its caption is now "Start" — the word
//    the card already used when there were no measurements.
//  * The latest card always said "Today": for a gallery photo from March, and
//    for the front Start photo itself when there is no gallery photo (the
//    same photo on both sides). It now says "Today" only for a photo logged
//    today; an older gallery photo shows its own date, as its gallery card
//    does ("Mar 15, 2026"); the Start photo in its place says "Start".
//  * With no photo at all, as before: "Start" and "Today".
// The Start photo's real date needs storage's object dates (a `list` read):
// recorded for the owner (a server dependency), not done here.
//
// MOCKED: a fake PostgREST/Storage server (the progress_latest_in_time_order
// pattern), with the Start photo, the gallery and the measurements chosen per
// test. HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission19/before_copies/np10/.

const _uid = '00000000-0000-4000-8000-0000000019a0';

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

/// The member's Start (front) photo is in storage.
bool _front = false;
List<Map<String, Object?>> _photos = [];
List<Map<String, Object?>> _measures = [];

Map<String, Object?> _gallery(String at) =>
    {'id': 'g', 'storage_path': '$_uid/gallery_1.jpg', 'logged_at': at};

/// A first measurement in June 2026.
final _june = [
  {'id': 'm1', 'waist_cm': 80.0, 'logged_at': '2026-06-01T12:00:00Z'},
];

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
      return _json([
        for (final p in paths)
          p.contains('gallery_') || (_front && p.endsWith('$_uid/front.jpg'))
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
      final there = object.contains('gallery_') ||
          (_front && object.endsWith('$_uid/front.jpg'));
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
    if (path.endsWith('/body_measurements')) {
      return _json(_measures, 200, request);
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    return _json(single ? {'weight_kg': 80.0} : [], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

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

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Measurements → Visual Comparison; the two captions, first then latest.
  Future<List<String?>> captions(WidgetTester t,
      {required bool front,
      required List<Map<String, Object?>> photos,
      required List<Map<String, Object?>> measures}) async {
    _front = front;
    _photos = photos;
    _measures = measures;
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
    await t.tap(find.text('Measurements'));
    await settle(t);
    expect(find.text('Visual Comparison'), findsOneWidget,
        reason: 'premise: the comparison is on screen');
    // Each photo card (as tall as ever: minHeight 186) ends with its
    // caption; the photo's own placeholder words come before it.
    final cards = find.byWidgetPredicate(
        (w) => w is ConstrainedBox && w.constraints.minHeight == 186);
    expect(cards, findsNWidgets(2), reason: 'premise: the two cards');
    String? caption(int i) => t
        .widgetList<Text>(
            find.descendant(of: cards.at(i), matching: find.byType(Text)))
        .last
        .data;
    final got = [caption(0), caption(1)];
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
    return got;
  }

  testWidgets(
      'the Start photo is not dated by the first measurement; an older '
      'gallery photo is not "Today"', (t) async {
    final got = await captions(t,
        front: true,
        // M19 · R-8: noon of a LOCAL Mar 15, so the expected day holds on
        // any host (as a UTC noon it read Mar 16 at UTC+12 and later).
        photos: [_gallery(DateTime(2026, 3, 15, 12).toUtc().toIso8601String())],
        measures: _june);
    expect(got.first, 'Start',
        reason: 'THE defect: the Start photo was captioned with the first '
            "measurement's month");
    expect(got.last, 'Mar 15, 2026',
        reason: 'THE defect: a March photo was called "Today"');
  });

  testWidgets('a gallery photo logged today is "Today"', (t) async {
    final got = await captions(t,
        front: true,
        photos: [_gallery(DateTime.now().toUtc().toIso8601String())],
        measures: _june);
    expect(got.last, 'Today');
  });

  testWidgets(
      'no gallery photo: the Start photo in the latest place is not called '
      '"Today"', (t) async {
    final got = await captions(t, front: true, photos: [], measures: _june);
    expect(got, ['Start', 'Start'],
        reason: 'THE defect: the same Start photo was "Jun 2026" on the '
            'left and "Today" on the right');
  });

  testWidgets('control: no photo at all reads as before', (t) async {
    final got = await captions(t, front: false, photos: [], measures: []);
    expect(got, ['Start', 'Today']);
  });
}
