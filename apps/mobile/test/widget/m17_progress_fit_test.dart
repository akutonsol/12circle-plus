import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-14 · Progress at the fit matrix.
//
// Found by acting on the progress review's F5: five tests (this mission's
// m17_progress_sheets_keyboard_test and four older ones) swallowed every
// RenderFlex overflow, citing the weight sheet's QAX-UI-01/02 — fixed in this
// mission. Without the filters 14 of their tests fail on overflows at nine
// OTHER sites (cplus-run/mission17/revpn5/ux14_probe_unfiltered_tests.log):
// the Weight tab's figure row and two section headers, the Measurements
// tab's header, rows, button and chart header, the Log Measurements title
// and the Progress Gallery header. Each now wraps, stacks or grows instead;
// nothing is shrunk, and at normal text on a 430 dp phone nothing moves
// (the controls). The five filters are removed.
//
// MOCKED: a fake PostgREST with a member's weight, measurement and photo
// rows. HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission17/before_copies/ux14/ (failfirst/m17_ux14_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017e4';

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

/// A member with a history on every tab.
class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    final now = DateTime.now().toUtc();
    String ago(int d) => now.subtract(Duration(days: d)).toIso8601String();
    if (path.endsWith('/user_profiles')) {
      final row = {'weight_kg': 82.4, 'weight_goal_kg': 75.0, 'height_cm': 180};
      return _json(single ? row : [row], request);
    }
    if (path.endsWith('/weight_logs')) {
      return _json([
        for (var i = 0; i < 12; i++)
          {
            'id': 'w-$i',
            'user_id': _uid,
            'weight_kg': 82.4 + i * 0.3,
            'logged_at': ago(i * 3),
          },
      ], request);
    }
    if (path.endsWith('/body_measurements')) {
      return _json([
        for (var i = 0; i < 4; i++)
          {
            'id': 'm-$i',
            'user_id': _uid,
            'chest_cm': 104.5 - i,
            'waist_cm': 88.5 + i,
            'hips_cm': 101.0,
            'logged_at': ago(i * 14),
          },
      ], request);
    }
    if (path.endsWith('/progress_photo_logs')) {
      final q = request.url.queryParameters;
      final rows = [
        for (var i = 0; i < 3; i++)
          {
            'id': 'p-$i',
            'user_id': _uid,
            'side': ['front', 'side', 'back'][i],
            'storage_path': null,
            'logged_at': ago(0),
          },
      ];
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      return _json(rows.skip(offset).toList(), request);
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
    return _json(single ? null : [], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r,
          {int status = 200}) =>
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
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 15; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    // Long enough for the client's own timers (as the other harnesses).
    await t.pump(const Duration(minutes: 2));
  }

  Finder screen() => find.byType(ProgressScreen);

  Future<void> tab(WidgetTester t, String name) async {
    // Progress draws its own tab bar: a row of three labels, which scrolls
    // sideways when they do not fit (UX-14).
    final label = find.text(name).first;
    await t.ensureVisible(label);
    await t.pump();
    await t.tap(label);
    await settle(t);
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets(
          '$w dp at ${s}x: every tab and the Log Measurements sheet '
          'fit, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await open(t);
        expect(find.text('CURRENT WEIGHT'), findsOneWidget,
            reason: 'premise: the Weight tab, loaded');
        expect(overflowsIn(t, seen, screen()), isEmpty,
            reason: 'THE defect: the Weight tab overflowed');
        expectTextNotShrunk(t, screen(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, screen());

        await tab(t, 'Measurements');
        expect(find.text('Body Progress'), findsOneWidget, reason: 'premise');
        expect(overflowsIn(t, seen, screen()), isEmpty,
            reason: 'THE defect: the Measurements tab overflowed');
        expectTextNotShrunk(t, screen(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, screen());

        await t.ensureVisible(find.text('Log Measurement'));
        await settle(t);
        await t.tap(find.text('Log Measurement'));
        await settle(t);
        final sheet = find.byType(LogMeasurementSheet);
        expect(sheet, findsOneWidget, reason: 'premise: the sheet');
        expect(overflowsIn(t, seen, sheet), isEmpty,
            reason: 'THE defect: the Log Measurements sheet overflowed');
        expectTextNotShrunk(t, sheet, s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, sheet);
        await t.tap(find.bySemanticsLabel('Close'));
        await settle(t);

        await tab(t, 'Photos');
        expect(find.text('Progress Gallery'), findsOneWidget,
            reason: 'premise');
        expect(overflowsIn(t, seen, screen()), isEmpty,
            reason: 'THE defect: the Photos tab overflowed');
        expectTextNotShrunk(t, screen(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, screen());
        await close(t);
      });
    }
  }

  testWidgets(
      'control: at 1x on 430 dp the figure and its unit share a line, '
      'and the three tabs share the bar evenly', (t) async {
    fitWindow(t, 430, 932, 1.0);
    await open(t);
    final figure = t.getRect(find.text('82.4'));
    final kg = t.getRect(find.text('kg').first);
    expect(kg.left, greaterThan(figure.right - 1));
    final weight = t.getRect(find.text('Weight').first);
    final photos = t.getRect(find.text('Photos').first);
    expect((weight.center.dy - photos.center.dy).abs(), lessThan(1));
    expect(photos.right, lessThanOrEqualTo(430), reason: 'no scrolling bar');
    await close(t);
  });

  testWidgets('control: where there is room, a header is one row', (t) async {
    // (The test font is about twice as wide as a phone's: 860 dp here is
    // about 430 on a phone.)
    fitWindow(t, 860, 932, 1.0);
    await open(t);
    final title = t.getRect(find.text('Recent History'));
    final viewAll = t.getRect(find.text('View All'));
    expect((title.center.dy - viewAll.center.dy).abs(), lessThan(4));
    expect(viewAll.left, greaterThan(title.right));
    await close(t);
  });

  // UX-21: the Weight tab's spread lines (headers, the chart's dates) keep
  // their last item at the right edge at normal size.
  testWidgets(
      'control (UX-21): at 1x on 390 dp the spread lines reach the '
      'right edge', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await open(t);
    expectSpreadsReachTheEdge(t, screen());
    await close(t);
  });

  // M17 · UX-55: each measurement field was named only by its unit: once
  // a figure was typed, a screen reader announced "82, cm" — not which
  // measurement. Each is named by the word drawn beside it.
  testWidgets(
      'Log Measurements: each field is announced by its measurement, '
      'with a figure in it', (t) async {
    final h = t.ensureSemantics();
    fitWindow(t, 390, 844 * 3, 1.0);
    await open(t);
    await tab(t, 'Measurements');
    await t.ensureVisible(find.text('Log Measurement'));
    await settle(t);
    await t.tap(find.text('Log Measurement'));
    await settle(t);
    final sheet = find.byType(LogMeasurementSheet);
    expect(sheet, findsOneWidget, reason: 'premise: the sheet');
    for (final name in const ['Chest', 'Waist', 'Hips', 'Arms', 'Thighs']) {
      final field = find.descendant(
          of: find
              .ancestor(
                  of: find.descendant(of: sheet, matching: find.text(name)),
                  matching: find.byType(Row))
              .first,
          matching: find.byType(TextField));
      expect(field, findsOneWidget, reason: 'premise: the $name field');
      await expectFieldNamed(t, field, name, text: '82');
    }
    h.dispose();
    await close(t);
  });
}
