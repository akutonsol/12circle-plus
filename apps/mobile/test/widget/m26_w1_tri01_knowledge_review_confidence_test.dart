import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 26 · W1 · M26-TRI-01 (TRIAGE_M26 §5), Knowledge Review's part: an
// attribute's `confidence` from `attribute_review_state` was read `as num?`
// twice, in the sort (intelligence_review_screen.dart:170) and in its card
// (:197). M23 · H-09 made a JSON null safe; a value sent as a string ("87",
// "high", or PostgREST's "NaN") still threw a TypeError in build and the
// profile never drew. Both are now read with `finiteNumberOrNull` (the
// NUM-08 / TIDY2 convention): a numeric string is its number; anything else
// is the site's existing missing value (sorts first as -1, the card's 0%, as
// H-09 has it for null), recorded. A JSON number is read exactly as before.
//
// MOCKED: a fake PostgREST answering the queue and attribute_review_state
// RPCs; an admin's confirmed profile (m23_p3_h09's harness).
// HOW TO SEE IT FAIL: intelligence_review_screen.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI01_before.log).

class _Server extends http.BaseClient {
  Map<String, Object?> attrs = const {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/rpc/intelligence_review_queue')) {
      return _json([
        {
          'exercise_id': 'e1',
          'name': 'Goblet Squat',
          'status': 'draft',
          'confidence': 80,
          'low_conf_count': 1,
        },
      ], request);
    }
    if (path.endsWith('/rpc/attribute_review_state')) {
      return _json(attrs, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

final _admin = User(
  id: '00000000-0000-4000-8000-0000000a2601',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-01T00:00:00Z',
);

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: const FlutterAuthClientOptions(
          localStorage: EmptyLocalStorage(), detectSessionInUri: false),
      debug: false,
    );
  });
  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, Map<String, Object?> attrs) async {
    server.attrs = attrs;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWith((ref) => _admin),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _admin.id, 'role': 'admin'}),
      ],
      child: const MaterialApp(home: IntelligenceReviewScreen()),
    ));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  double topOf(WidgetTester t, String text) => t.getTopLeft(find.text(text)).dy;

  for (final (name, value) in [
    ('the string "high"', 'high' as Object),
    ('PostgREST\'s "NaN"', 'NaN'),
    ('PostgREST\'s "-Infinity"', '-Infinity'),
    ('a bool (true)', true),
  ]) {
    testWidgets(
        'THE defect: a confidence that is $name draws as the missing one '
        '(first, 0%, recorded) instead of throwing', (t) async {
      await open(t, {
        'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
        'movement_pattern': {'confidence': value, 'review_status': 'pending'},
        'equipment': {'confidence': 95, 'review_status': 'auto'},
      });
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(intelligence_review_screen:170/:197)');
      expect(find.text('Goblet Squat'), findsOneWidget);
      expect(find.text('movement pattern'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget,
          reason: "the card's existing missing value");
      expect(topOf(t, 'movement pattern'), lessThan(topOf(t, 'primary muscle')),
          reason: 'sorts first, as a missing one (H-09)');
      expect(topOf(t, 'primary muscle'), lessThan(topOf(t, 'equipment')));
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(allOf(contains('confidence'), contains('$value'))));
      await close(t);
    });
  }

  testWidgets(
      'THE defect: a numeric string "87" is 87 (87%, sorted as 87), nothing '
      'recorded', (t) async {
    await open(t, {
      'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
      'movement_pattern': {'confidence': '87', 'review_status': 'pending'},
      'equipment': {'confidence': 95, 'review_status': 'auto'},
    });
    expect(t.takeException(), isNull);
    expect(find.text('87%'), findsOneWidget);
    expect(topOf(t, 'primary muscle'), lessThan(topOf(t, 'movement pattern')));
    expect(topOf(t, 'movement pattern'), lessThan(topOf(t, 'equipment')));
    expect(notFinite(), isEmpty);
    await close(t);
  });

  testWidgets('CONTROL: numbers keep their low-first order and figures',
      (t) async {
    await open(t, {
      'equipment': {'confidence': 95, 'review_status': 'auto'},
      'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
      'movement_pattern': {'confidence': 0, 'review_status': 'pending'},
    });
    expect(t.takeException(), isNull);
    expect(find.text('60%'), findsOneWidget);
    expect(find.text('95%'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(topOf(t, 'movement pattern'), lessThan(topOf(t, 'primary muscle')));
    expect(topOf(t, 'primary muscle'), lessThan(topOf(t, 'equipment')));
    expect(notFinite(), isEmpty);
    await close(t);
  });

  testWidgets(
      'CONTROL: a null confidence is first at 0%, nothing recorded '
      '(H-09)', (t) async {
    await open(t, {
      'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
      'movement_pattern': {'confidence': null, 'review_status': 'pending'},
    });
    expect(t.takeException(), isNull);
    expect(find.text('0%'), findsOneWidget);
    expect(topOf(t, 'movement pattern'), lessThan(topOf(t, 'primary muscle')));
    expect(notFinite(), isEmpty);
    await close(t);
  });
}
