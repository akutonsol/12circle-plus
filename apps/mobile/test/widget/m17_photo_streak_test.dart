import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · CN-6 · Progress → Photos: the STREAK.
//
// It was counted over the 10 newest photo rows, the ones the gallery reads.
// Photos are logged an angle at a time, so a member who logs front, side and
// back every day showed 4 for a 6-day run, and could never pass 4. The days
// are now read on their own, newest first, a page (200 rows) at a time until
// the run has ended. A failed read fails the load like every other read on
// this screen: never a number standing in for one it does not know.
// (The DST half of CN-6 is m17_photo_streak_days_test.dart.)
//
// MOCKED: a fake PostgREST (order, offset and limit as PostgREST applies them;
// a column the table does not have is refused, as PostgREST does).
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission17/before_copies/cn6/ (failfirst/m17_cn6_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017c6';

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

/// `progress_photo_logs`' columns: the baseline's six
/// (000_baseline_preexisting_tables.sql) and the three migration 003 adds.
const _photoColumns = {
  'id',
  'user_id',
  'front_path',
  'side_path',
  'back_path',
  'note',
  'storage_path',
  'side',
  'logged_at',
};

/// Photo rows, three angles a day; everything else empty.
class _Server extends http.BaseClient {
  List<Map<String, Object?>> photos = const [];
  bool failSecondPage = false;
  final photoReads = <Map<String, String>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final q = request.url.queryParameters;
    if (path.endsWith('/progress_photo_logs')) {
      photoReads.add(q);
      // PostgREST refuses a column the table does not have (review of CN-6:
      // the streak asked for `created_at`, and this fake did not check).
      final unknown = (q['select'] ?? '*')
          .split(',')
          .map((c) => c.trim())
          .where((c) => c != '*' && !_photoColumns.contains(c));
      if (unknown.isNotEmpty) {
        return _json({
          'code': '42703',
          'message':
              'column progress_photo_logs.${unknown.first} does not exist',
        }, request, status: 400);
      }
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      if (failSecondPage && offset > 0) {
        return _json({'message': 'simulated failure', 'code': 'XX000'}, request,
            status: 500);
      }
      final sorted = [...photos]..sort((a, b) =>
          (b['logged_at'] as String).compareTo(a['logged_at'] as String));
      final limit = int.tryParse(q['limit'] ?? '') ?? sorted.length;
      return _json(sorted.skip(offset).take(limit).toList(), request);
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
    if (path.contains('/storage/v1/object/sign/')) {
      return _json({
        'statusCode': '404',
        'error': 'not_found',
        'message': 'Object not found'
      }, request, status: 400);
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

/// [angles] photos a day at local noon, on each of the [days] days ending
/// [endingDaysAgo] days ago.
List<Map<String, Object?>> _photos(int days,
    {int angles = 3, int endingDaysAgo = 0}) {
  final now = DateTime.now();
  return [
    for (var d = endingDaysAgo; d < endingDaysAgo + days; d++)
      for (var a = 0; a < angles; a++)
        {
          'id': 'p-$d-$a',
          'user_id': _uid,
          'side': ['front', 'side', 'back'][a % 3],
          'storage_path': null,
          'logged_at': DateTime(now.year, now.month, now.day - d, 12, a)
              .toUtc()
              .toIso8601String(),
        },
  ];
}

final _server = _Server();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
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
  });

  setUp(() {
    _server
      ..photos = const []
      ..failSecondPage = false
      ..photoReads.clear();
  });

  /// The screen keeps an animation running, so it never settles. A body of
  /// 200 rows is decoded off the test's fake clock (postgrest uses an
  /// isolate for large bodies), so real time is let through as well.
  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openPhotos(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
    final tab = find.text('Photos');
    if (tab.evaluate().isNotEmpty) {
      await t.tap(tab.first);
      await settle(t);
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// The figure under STREAK.
  String streak(WidgetTester t) {
    final card = find
        .ancestor(of: find.text('STREAK'), matching: find.byType(Column))
        .first;
    final texts = t
        .widgetList<Text>(
            find.descendant(of: card, matching: find.byType(Text)))
        .map((w) => w.data)
        .toList();
    return texts[texts.indexOf('STREAK') + 1]!;
  }

  testWidgets('three angles a day for 6 days: 6, not 4', (t) async {
    _server.photos = _photos(6);
    await openPhotos(t);
    expect(streak(t), '6',
        reason: 'THE defect: counted over the 10 newest rows — 3⅓ days');
    await close(t);
  });

  testWidgets('a run longer than a page (80 days, 240 rows) is read to its end',
      (t) async {
    _server.photos = _photos(80);
    await openPhotos(t);
    expect(streak(t), '80');
    expect(_server.photoReads.where((q) => q['offset'] != null).length, 2,
        reason: 'two pages of 200 were read, and no more');
    await close(t);
  });

  testWidgets('the read stops at the gap: a page, not the whole history',
      (t) async {
    // 5 days, a day without, then 100 more days: 315 rows.
    _server.photos = [..._photos(5), ..._photos(100, endingDaysAgo: 6)];
    await openPhotos(t);
    expect(streak(t), '5');
    expect(_server.photoReads.where((q) => q['offset'] != null).length, 1,
        reason: 'the gap was inside the first page');
    await close(t);
  });

  testWidgets('a failed page fails the load: no streak figure is drawn',
      (t) async {
    _server
      ..photos = _photos(80)
      ..failSecondPage = true;
    await openPhotos(t);
    expect(find.text('Could not load your progress'), findsOneWidget);
    expect(find.text('STREAK'), findsNothing,
        reason: 'a figure it does not know is not drawn');
    await close(t);
  });

  // Review of CN-6 (P0): the streak asked for `created_at`, which the table
  // does not have, so on the real schema every Progress load failed.
  testWidgets(
      'the streak read asks only for columns the table has, '
      'and breaks ties by id', (t) async {
    _server.photos = _photos(2);
    await openPhotos(t);
    expect(find.text('Could not load your progress'), findsNothing,
        reason: 'THE defect: PostgREST refused created_at');
    expect(streak(t), '2');
    final streakReads = _server.photoReads.where((q) => q['offset'] != null);
    expect(streakReads, isNotEmpty, reason: 'premise: the streak was read');
    for (final q in streakReads) {
      expect(q['select'], 'logged_at');
      expect(q['order'], startsWith('logged_at.desc'));
      expect(q['order'], contains(',id.'),
          reason: 'a page boundary between rows of one instant neither '
              'skips nor repeats one');
    }
    await close(t);
  });

  testWidgets('control: one photo a day for 3 days is 3', (t) async {
    _server.photos = _photos(3, angles: 1);
    await openPhotos(t);
    expect(streak(t), '3');
    await close(t);
  });

  testWidgets('control: no photo today is 0, as before', (t) async {
    _server.photos = _photos(4, endingDaysAgo: 1);
    await openPhotos(t);
    expect(streak(t), '0');
    await close(t);
  });
}
