import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import '../support/fit_matrix.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · UX-17 · Nutrition at large text.
//
// Found by a fit-matrix sweep of Meals, the Nutrition overview and the
// splash (probe and log: cplus-run/mission17/nufit/). The splash fits all 16
// cases; the other two overflowed at nine places, four of them already at 1×
// in the test font on a 320–390 dp phone:
//  * Meals: the kcal figure in its 120 dp ring (from 2×), each macro row
//    ("Protein … 24/160g"), the "Nutrition Insight" header;
//  * Nutrition: the header ("Nutrition" … "Log Meal"), the kcal figure in its
//    100 dp ring (from 2×), the Water header, "Today's Meals … + Add", a
//    meal row's kcal / protein column, each macro bar's label row.
// Above 1.3× the figure now goes under its ring and the details under both
// (as Home's score ring, UX-1); rows wrap; a meal's figures go under its
// name when they need more than 35% of the row. Nothing is shrunk. At 1× on
// a 390 dp phone the figure is in the ring, as before (control).
//
// Harness: a signed-in member over a fake PostgREST with two meals and a
// plan (as no_invented_trend_or_water_test). MOCKED.
// HOW TO SEE IT FAIL: the two files in cplus-run/mission17/before_copies/ux17/
// (failfirst/m17_ux17_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f00d1';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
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

class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    final now = DateTime.now().toUtc().toIso8601String();
    if (path.endsWith('/nutrition_logs') && request.method == 'GET') {
      return _json([
        {
          'id': 'n1',
          'user_id': _uid,
          'meal_type': 'breakfast',
          'food_name': 'Greek yoghurt with honey and granola',
          'calories': 420,
          'protein': 24,
          'carbs': 52,
          'fat': 12,
          'amount_g': 250,
          'serving_unit': 'g',
          'logged_at': now
        },
        {
          'id': 'n2',
          'user_id': _uid,
          'meal_type': 'lunch',
          'food_name': 'Chicken burrito bowl',
          'calories': 780,
          'protein': 48,
          'carbs': 88,
          'fat': 22,
          'amount_g': 450,
          'serving_unit': 'g',
          'logged_at': now
        },
      ], 200, request);
    }
    if (path.endsWith('/client_nutrition_plans')) {
      final row = {
        'client_id': _uid,
        'calories_target': 2400,
        'protein_target': 160,
        'carbs_target': 260,
        'fat_target': 80,
        'water_target': 8,
        'is_active': true
      };
      return _json(single ? row : [row], 200, request);
    }
    return _json(single ? null : [], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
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

  Future<void> show(WidgetTester t, Widget screen) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 15; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 3));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      // Tall: all of each screen is laid out and painted.
      testWidgets('$w dp at ${s}x: Meals fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 3, s);
        await show(t, const MealsDashboardScreen());
        final screen = find.byType(MealsDashboardScreen);
        expect(find.text('1200'), findsOneWidget,
            reason: 'premise: the meals are read');
        expect(overflowsIn(t, seen, screen), isEmpty,
            reason: 'THE defect: the ring, a macro row or the insight header '
                'overflowed');
        expectTextNotShrunk(t, screen, s);
        // M17 · UX-48: and no chip's words cut off by its strip.
        expectStripTextNotClipped(t, screen);
        // M17 · UX-50: nor any text's, anywhere on the screen.
        expectNoTextClipped(t, screen);
        await close(t);
      });

      testWidgets('$w dp at ${s}x: Nutrition fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 3, s);
        await show(t, const NutritionScreen());
        final screen = find.byType(NutritionScreen);
        expect(find.text('Chicken burrito bowl'), findsOneWidget,
            reason: 'premise: the meals are read');
        expect(overflowsIn(t, seen, screen), isEmpty,
            reason: 'THE defect: a header, the ring, a meal row or a macro '
                'bar overflowed');
        expectTextNotShrunk(t, screen, s);
        // M17 · UX-48: and no chip's words cut off by its strip.
        expectStripTextNotClipped(t, screen,
            // Mission 18 · R4-F3: its one strip (the meal tabs) is in the
            // Add Meal sheet, which this does not open.
            noStripReason: 'the meal tabs are in the Add Meal sheet');
        // M17 · UX-50: nor any text's, anywhere on the screen.
        expectNoTextClipped(t, screen);
        await close(t);
      });
    }
  }

  /// The ring's box: the sized box around its painter.
  Rect ring(WidgetTester t, Finder screen) => t.getRect(find
      .ancestor(
          of: find.descendant(of: screen, matching: find.byType(CustomPaint)),
          matching: find.byWidgetPredicate((w) =>
              w is SizedBox &&
              w.width != null &&
              w.width == w.height &&
              w.width! >= 100))
      .first);

  testWidgets(
      'control: at 1x on 390 dp the kcal figure is in the ring, on '
      'both screens', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await show(t, const MealsDashboardScreen());
    var screen = find.byType(MealsDashboardScreen);
    var figure = t.getRect(
        find.descendant(of: screen, matching: find.text('1200')).first);
    expect(ring(t, screen).contains(figure.center), isTrue);
    await close(t);
    await show(t, const NutritionScreen());
    screen = find.byType(NutritionScreen);
    figure = t.getRect(
        find.descendant(of: screen, matching: find.text('1200')).first);
    expect(ring(t, screen).contains(figure.center), isTrue);
    await close(t);
  });

  // UX-21: the lines that are Wraps for large text keep their second item at
  // the right edge at normal size ("+ Add", "Log Meal", a macro's figures).
  testWidgets(
      'control (UX-21): at 1x on 390 dp the spread lines reach the '
      'right edge, on both screens', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await show(t, const MealsDashboardScreen());
    expectSpreadsReachTheEdge(t, find.byType(MealsDashboardScreen));
    await close(t);
    await show(t, const NutritionScreen());
    expectSpreadsReachTheEdge(t, find.byType(NutritionScreen));
    await close(t);
  });
}
