import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M15 · the Weight tab of /progress.
//
//  * The Weight History chart with exactly ONE weigh-in drew a made-up
//    six-point rising curve ending top right: a trend the member never logged.
//  * "WEEKLY AVG" was the mean of the last seven ENTRIES whatever their dates,
//    or, with fewer than seven, just the current weight: three weigh-ins this
//    week showed the latest one, and seven spread over two months were called
//    a week.
//
// The screen is driven against a fake PostgREST, as in
// progress_latest_in_time_order_test.dart; the weigh-ins are dated relative to
// now so the seven-day window is the real one.

const _uid = '00000000-0000-4000-8000-0000000b0d1f';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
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

String _ago(Duration d) => DateTime.now().toUtc().subtract(d).toIso8601String();

class _Server extends http.BaseClient {
  List<Map<String, Object?>> weights = const [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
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
      ], 200, request);
    }
    if (path.contains('/storage/v1/object/sign/')) {
      return _json({'statusCode': '404', 'error': 'not_found',
          'message': 'Object not found'}, 400, request);
    }
    if (path.endsWith('/weight_logs')) return _rows(weights, request);
    if (path.endsWith('/progress_photo_logs')) return _rows(const [], request);
    if (path.endsWith('/body_measurements')) return _rows(const [], request);
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    return _json(single ? {'weight_kg': 70.0, 'weight_goal_kg': 75.0} : [],
        200, request);
  }

  /// PostgREST's `order=logged_at.desc|asc` and `limit=`.
  http.StreamedResponse _rows(
      List<Map<String, Object?>> rows, http.BaseRequest request) {
    final q = request.url.queryParameters;
    final sorted = [...rows]..sort((a, b) =>
        (a['logged_at'] as String).compareTo(b['logged_at'] as String));
    final order = q['order'] ?? '';
    final list = order.contains('.desc') ? sorted.reversed.toList() : sorted;
    final limit = int.tryParse(q['limit'] ?? '');
    return _json(limit == null ? list : list.take(limit).toList(), 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _server = _Server();

void main() {
  group('on the screen', () {
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await Supabase.initialize(
        url: 'http://127.0.0.1:1',
        publishableKey: 'test-publishable-key',
        httpClient: _server,
        authOptions: FlutterAuthClientOptions(
          localStorage: _SeededSession(),
          pkceAsyncStorage: _MemoryStore(),
        ),
        debug: false,
      );
    });

    /// The screen keeps an animation running, so it never settles.
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> open(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
          const ProviderScope(child: MaterialApp(home: ProgressScreen())));
      await settle(tester);
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    }

    /// The value drawn in the stat card labelled [label].
    String? statValue(WidgetTester tester, String label) {
      final card = find.ancestor(
          of: find.text(label), matching: find.byType(Column)).first;
      return tester
          .widgetList<Text>(find.descendant(of: card, matching: find.byType(Text)))
          .map((t) => t.data)
          .firstWhere((d) => d != label);
    }

    testWidgets('WEEKLY AVG is the mean of this week\'s weigh-ins', (tester) async {
      _server.weights = [
        {'id': 'w1', 'weight_kg': 84.0, 'logged_at': _ago(const Duration(hours: 2))},
        {'id': 'w2', 'weight_kg': 82.0, 'logged_at': _ago(const Duration(days: 2))},
        {'id': 'w3', 'weight_kg': 80.0, 'logged_at': _ago(const Duration(days: 5))},
        {'id': 'w4', 'weight_kg': 100.0, 'logged_at': _ago(const Duration(days: 10))},
      ];
      await open(tester);
      expect(find.text('WEEKLY AVG'), findsOneWidget, reason: 'premise');
      expect(statValue(tester, 'WEEKLY AVG'), '82.0',
          reason: 'THE defect: fewer than seven entries showed the current weight');
      await close(tester);
    });

    testWidgets('no weigh-in in the last seven days: WEEKLY AVG says "--"',
        (tester) async {
      _server.weights = [
        {'id': 'w1', 'weight_kg': 84.0, 'logged_at': _ago(const Duration(days: 9))},
        {'id': 'w2', 'weight_kg': 86.0, 'logged_at': _ago(const Duration(days: 20))},
      ];
      await open(tester);
      expect(statValue(tester, 'WEEKLY AVG'), '--');
      expect(find.text('84.0'), findsOneWidget,
          reason: 'CONTROL: the current weight is still the latest weigh-in');
      await close(tester);
    });

    testWidgets('one weigh-in: the chart ends on that one point, centred',
        (tester) async {
      _server.weights = [
        {'id': 'w1', 'weight_kg': 84.0, 'logged_at': _ago(const Duration(hours: 2))},
      ];
      await open(tester);
      final chart = find.byWidgetPredicate((w) =>
          w is CustomPaint &&
          w.painter.runtimeType.toString() == '_WeightChartPainter');
      expect(chart, findsOneWidget, reason: 'premise: the chart is drawn');
      final size = tester.getSize(chart);
      // The end dot (a glow, then the dot) is drawn at the last point. The
      // invented curve put it at the top right corner.
      final c = Offset(size.width / 2, size.height / 2);
      expect(
          tester.renderObject(chart),
          paints
            ..circle(x: c.dx, y: c.dy, radius: 5)
            ..circle(x: c.dx, y: c.dy, radius: 4));
      await close(tester);
    });
  });
}
