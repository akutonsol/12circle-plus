// Mission 24 · M23-NF-07 (NU-5) · a negative coach nutrition target crashed
// both nutrition screens.
//
// `client_nutrition_plans` has no CHECK on its targets (QA, integer columns),
// `assign_nutrition_plan` does not check the sign, and the pre-M15 coach form
// sent "-70". With such a row, `(goal - x).clamp(0, goal)` threw ArgumentError
// while building: the Nutrition overview's "remaining" (nutrition_screen.dart)
// and CoachInsightCard (widgets/coach_insight_card.dart), and the Meals
// dashboard's insight (meals_dashboard_screen.dart, _CoachCard).
//
// Only the crash is fixed. A negative upper bound would throw, so the bound is
// floored at 0 (`goal > 0 ? goal : 0`, which also covers -0.0: REVIEW_M M-6).
// For a negative target the result then equals the existing lower bound,
// nothing remains, whichever non-throwing bound is used; for a target of 0 or
// more the bound, and so what is shown, is unchanged. No bar or ring is
// touched here, and the advice shown follows from the existing branches. The
// stored value is shown as it is and never rewritten. What a negative target
// SHOULD mean is not decided here (OD-M18-121 / OD-M18-119).
//
// NaN cannot reach either screen: the columns are integers, and the provider
// reads them `as num?`, so anything else is a failed read ("Couldn't load your
// targets", existing). CoachInsightCard takes doubles, so NaN is tried on it
// directly.
//
// Harness: nutrition_targets_failed_read_not_invented_test.dart's (the real
// screens over the real provider and a fake PostgREST), copied. MOCKED.
// HOW TO SEE IT FAIL: the three lib files before M24 (logs/NF-07_before.log).

import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/nutrition_screen.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/coach_insight_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

const _uid = '00000000-0000-4000-8000-0000000f0007';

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
  Map<String, Object?>? plan;

  /// Every request that is not a read.
  final writes = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method != 'GET' && request.method != 'HEAD') {
      writes.add('${request.method} $path');
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (path.endsWith('/client_nutrition_plans') && request.method == 'GET') {
      return _json(single ? plan : [if (plan != null) plan], 200, request);
    }
    return _json(single ? null : [], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

/// What a target of 0 already gets, with nothing logged today (existing).
const _zeroInsight =
    "Great work — you've hit your protein goal for today. Keep it up!";
const _zeroMealsInsight =
    'Great progress today! Stay consistent and hit your remaining macro targets.';

const _plans = <String, Map<String, Object?>>{
  'negative': {
    'calories_target': -1500,
    'protein_g': -70,
    'carbs_g': -20,
    'fat_g': -5
  },
  'zero': {'calories_target': 0, 'protein_g': 0, 'carbs_g': 0, 'fat_g': 0},
  // REVIEW_M M-6: below every number but 0 would still throw: -0.0 is not
  // `< 0`, and clamp(0, -0.0) throws. Encoded and decoded as -0.0.
  '-0.0': {
    'calories_target': -0.0,
    'protein_g': -0.0,
    'carbs_g': -0.0,
    'fat_g': -0.0
  },
  'null': {
    'calories_target': null,
    'protein_g': null,
    'carbs_g': null,
    'fat_g': null
  },
  'NaN': {
    'calories_target': 'NaN',
    'protein_g': 'NaN',
    'carbs_g': 'NaN',
    'fat_g': 'NaN'
  },
  'positive': {
    'calories_target': 1500,
    'protein_g': 160,
    'carbs_g': 150,
    'fat_g': 50
  },
};

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    server.plan = null;
    server.writes.clear();
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  group('Nutrition (overview, CoachInsightCard)', () {
    // What each target shows: the calorie line, what remains, the insight.
    const expected = <String, (String, String, String)>{
      'negative': ('0 / -1500 kcal', '0 remaining', _zeroInsight),
      'zero': ('0 / 0 kcal', '0 remaining', _zeroInsight),
      '-0.0': ('0 / 0 kcal', '0 remaining', _zeroInsight),
      'null': (
        '0 / 2000 kcal',
        '2000 remaining',
        'You still need 120g protein today. '
            'Try adding chicken, Greek yogurt, or a protein shake.'
      ),
      'positive': (
        '0 / 1500 kcal',
        '1500 remaining',
        'You still need 160g protein today. '
            'Try adding chicken, Greek yogurt, or a protein shake.'
      ),
    };
    for (final MapEntry(key: what, value: (line, remaining, insight))
        in expected.entries) {
      testWidgets('$what target: renders', (t) async {
        server.plan = _plans[what];
        await open(t, const NutritionScreen());
        expect(t.takeException(), isNull,
            reason: 'THE defect (negative): ArgumentError from clamp(0, goal)');
        expect(find.text(line), findsOneWidget,
            reason: 'the stored target, as it is');
        expect(find.text(remaining), findsOneWidget);
        expect(find.text(insight), findsOneWidget);
        expect(find.text("Couldn't load your targets"), findsNothing);
        expect(server.writes, isEmpty, reason: 'nothing is rewritten');
      });
    }

    testWidgets('NaN target: not a number is a failed read (existing)',
        (t) async {
      server.plan = _plans['NaN'];
      await open(t, const NutritionScreen());
      expect(t.takeException(), isNull);
      expect(find.text("Couldn't load your targets"), findsOneWidget);
      expect(server.writes, isEmpty);
    });
  });

  group('Meals dashboard (calorie card, insight)', () {
    // The protein row and the insight.
    const expected = <String, (String, String)>{
      'negative': ('0/-70g', _zeroMealsInsight),
      'zero': ('0/0g', _zeroMealsInsight),
      '-0.0': ('0/0g', _zeroMealsInsight),
      'null': (
        '0/120g',
        'You still need 120g protein today. Try adding '
            'chicken, Greek yogurt, or a protein shake.'
      ),
      'positive': (
        '0/160g',
        'You still need 160g protein today. Try adding '
            'chicken, Greek yogurt, or a protein shake.'
      ),
    };
    for (final MapEntry(key: what, value: (protein, insight))
        in expected.entries) {
      testWidgets('$what target: renders', (t) async {
        server.plan = _plans[what];
        await open(t, const MealsDashboardScreen());
        expect(t.takeException(), isNull,
            reason: 'THE defect (negative): ArgumentError from clamp(0, goal)');
        // findsWidgets: with a 0 plan, carbs and fat read "0/0g" too.
        expect(find.text(protein), findsWidgets,
            reason: 'the stored target, as it is');
        expect(find.text(insight), findsOneWidget);
        expect(find.text("Couldn't load your targets"), findsNothing);
        expect(server.writes, isEmpty, reason: 'nothing is rewritten');
      });
    }

    testWidgets('NaN target: not a number is a failed read (existing)',
        (t) async {
      server.plan = _plans['NaN'];
      await open(t, const MealsDashboardScreen());
      expect(t.takeException(), isNull);
      expect(find.text("Couldn't load your targets"), findsOneWidget);
      expect(server.writes, isEmpty);
    });
  });

  group('CoachInsightCard, given the targets directly', () {
    Future<String> said(WidgetTester t,
        {required double proteinGoal, required double calorieGoal}) async {
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: CoachInsightCard(
                  protein: 20,
                  proteinGoal: proteinGoal,
                  calories: 300,
                  calorieGoal: calorieGoal))));
      expect(t.takeException(), isNull);
      return t
          .widgetList<Text>(find.byType(Text))
          .map((w) => w.data ?? '')
          .firstWhere((s) => s.length > 20);
    }

    testWidgets(
        'a negative target: nothing remains (the existing lower bound), '
        'as for 0', (t) async {
      final zero = await said(t, proteinGoal: 0, calorieGoal: 0);
      expect(zero, _zeroInsight, reason: 'premise: the existing 0 case');
      expect(await said(t, proteinGoal: -70, calorieGoal: -1500), zero,
          reason: 'THE defect: ArgumentError from clamp(0, goal)');
      expect(await said(t, proteinGoal: -70, calorieGoal: 1500), zero);
      expect(
          await said(t, proteinGoal: 160, calorieGoal: -1500), contains('140g'),
          reason: 'a negative calorie target alone does not change the '
              'protein advice');
    });

    testWidgets('a -0.0 target: nothing remains, as for 0 (REVIEW_M M-6)',
        (t) async {
      final zero = await said(t, proteinGoal: 0, calorieGoal: 0);
      expect(await said(t, proteinGoal: -0.0, calorieGoal: -0.0), zero,
          reason: 'clamp(0, -0.0) threw: -0.0 is not < 0');
    });

    testWidgets('NaN renders, as before', (t) async {
      expect(await said(t, proteinGoal: double.nan, calorieGoal: double.nan),
          isNotEmpty);
    });

    testWidgets('control: a valid target', (t) async {
      expect(await said(t, proteinGoal: 160, calorieGoal: 2000),
          contains('You still need 140g protein today.'));
      expect(await said(t, proteinGoal: 40, calorieGoal: 2000),
          contains('just 20g more protein'));
    });
  });
}
