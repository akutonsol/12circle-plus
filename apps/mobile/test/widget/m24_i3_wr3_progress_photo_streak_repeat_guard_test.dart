import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 3 · batch FIKD · REVIEW_W W-R3 (Progress half).
//
// Progress → Photos reads the STREAK's days with a pager of its own
// (`_readPhotoStreak`, 200 rows a page, newest first) until the run of days
// has ended inside what was read. It had none of readAllRows' guard against a
// server that does not honour the requested range (a proxy or a cache
// dropping `offset`): for a run longer than a page, every page was the first
// page again, the run never ended inside it, and the load never finished
// (the screen stayed on its spinner while the rows grew without bound). The
// pager now stops at the first full page that repeats the one before it, as
// readAllRows does, and the load fails as any failed read fails it ("Could
// not load your progress", the screen's existing failure). A correct
// server's pages are read, and the streak shown, as before.
//
// readAllRows compares the rows' `id`s. This read selects `logged_at` only
// (m17_photo_streak_test.dart pins that `select`), so a page is compared by
// its `logged_at` values: two full pages of a correct server, newest first,
// are the same only if all 400 rows were logged at one instant.
//
// MOCKED: m17_photo_streak_test.dart's fake PostgREST (order, offset and
// limit as PostgREST applies them; a column the table does not have is
// refused), which can ignore `offset`.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission24/impl/I3_FIKD/before/.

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
  final photoReads = <Map<String, String>>[];

  /// Answers every photo read as if `offset` were 0 (a proxy or cache that
  /// drops it).
  bool ignoreOffset = false;

  /// The fake's own stop: past this many photo reads it refuses (500), so a
  /// read that never ends fails the load instead of hanging the test.
  static const pageCap = 25;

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
      if (photoReads.length > pageCap) {
        return _json(
            {'message': 'fake: too many reads', 'code': 'XX000'}, request,
            status: 500);
      }
      final offset = ignoreOffset ? 0 : int.tryParse(q['offset'] ?? '') ?? 0;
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
            'error': storageObjectMissingError,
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
  final reported = <AppFailure>[];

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
      ..ignoreOffset = false
      ..photoReads.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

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

  Iterable<Map<String, String>> streakReads() =>
      _server.photoReads.where((q) => q['offset'] != null);

  testWidgets(
      'a server that answers every page as the first: the read stops at the '
      'repeat and the load fails', (t) async {
    _server
      ..photos = _photos(80) // 240 rows: the run is longer than a page
      ..ignoreOffset = true;
    await openPhotos(t);
    expect(streakReads().length, 2,
        reason: 'THE defect: the same 200 rows came back for every offset '
            'and were asked for again, without end (stopped only by the '
            'fake at ${_Server.pageCap} reads)');
    expect(
        reported.where((f) =>
            f.origin == 'ProgressScreen._loadData' &&
            '${f.error}'.contains('did not advance')),
        hasLength(1),
        reason: 'the load failed on the repeated page, and it is recorded');
    expect(find.text('Could not load your progress'), findsOneWidget,
        reason: 'the screen\'s existing failure, as for any failed read');
    expect(find.text('STREAK'), findsNothing,
        reason: 'a figure it does not know is not drawn');
    await close(t);
  });

  testWidgets('control: a run of 150 days (450 rows) is read to its end',
      (t) async {
    _server.photos = _photos(150);
    await openPhotos(t);
    expect(streak(t), '150');
    expect(streakReads().map((q) => q['offset']), ['0', '200', '400']);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('control: one photo a day for 250 days, a full page each time',
      (t) async {
    // Every page full and every page different: never taken for a repeat.
    _server.photos = _photos(250, angles: 1);
    await openPhotos(t);
    expect(streak(t), '250');
    expect(streakReads().length, 2);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('control: a run that ends inside the first page, as before',
      (t) async {
    _server.photos = [..._photos(5), ..._photos(100, endingDaysAgo: 6)];
    await openPhotos(t);
    expect(streak(t), '5');
    expect(streakReads().length, 1);
    await close(t);
  });
}
