import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/content_review_queue_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 26 · W1 · M26-TRI-01 (TRIAGE_M26 §5), Review Queue's part: the
// exercise card read `ai_confidence` `as num?` (content_review_queue_screen
// .dart:262), and the certification matrix read `overall_pct` and
// `projected_pct` from `exercise_certification` the same way (:150-151). A
// value sent as a string ("87", "high", or PostgREST's "NaN" for a
// non-finite `numeric`) or any other non-number threw a TypeError in build,
// and the reviewer's card was lost. All three are now read with
// `finiteNumberOrNull` (the NUM-08 / TIDY2 convention): a numeric string is
// its number; anything else is the site's existing value for a missing one
// ("no confidence"; the matrix's 0, "0/100"), recorded. A JSON number is
// read exactly as before.
//
// MOCKED: a fake PostgREST answering the queue read and the certification
// RPC; an admin's confirmed profile (m19_review_queue_failure_test's).
// HOW TO SEE IT FAIL: content_review_queue_screen.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI01_before.log).

class _Server extends http.BaseClient {
  Object? confidence;
  Object? overall;
  Object? projected;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/rest/v1/exercises')) {
      return _json([
        {
          'id': 'ex-1',
          'name': 'Goblet Squat',
          'muscle_group': 'Legs',
          'equipment': 'Dumbbell',
          'content_status': 'under_review',
          'ai_confidence': confidence,
        },
      ], request);
    }
    if (path.endsWith('/rpc/exercise_certification')) {
      return _json({
        'overall_pct': overall,
        'projected_pct': projected,
        'workout_builder': true,
        'proj_workout_builder': true,
      }, request);
    }
    return _json(null, request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

final _admin = User(
  id: '00000000-0000-4000-8000-0000000a2602',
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

  Future<void> open(WidgetTester t,
      {Object? confidence, Object? overall, Object? projected}) async {
    server
      ..confidence = confidence
      ..overall = overall
      ..projected = projected;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWith((ref) => _admin),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _admin.id, 'role': 'admin'}),
      ],
      child: const MaterialApp(home: ContentReviewQueueScreen()),
    ));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  for (final (name, value) in [
    ('the string "high"', 'high' as Object),
    ('PostgREST\'s "NaN"', 'NaN'),
    ('PostgREST\'s "Infinity"', 'Infinity'),
    ('a bool (true)', true),
  ]) {
    testWidgets(
        'THE defect: an ai_confidence that is $name is "no confidence" '
        '(recorded); the card builds', (t) async {
      await open(t, confidence: value, overall: 40, projected: 75);
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(content_review_queue_screen:262)');
      expect(find.text('Goblet Squat'), findsOneWidget);
      expect(find.text('no confidence'), findsOneWidget);
      expect(find.text('40/100'), findsOneWidget,
          reason: 'the matrix, as before');
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(allOf(contains('ai_confidence'), contains('$value'))));
      await close(t);
    });

    testWidgets(
        'THE defect: an overall_pct and projected_pct that are $name are the '
        "matrix's existing 0 (0/100, recorded); the card builds", (t) async {
      await open(t, confidence: 80, overall: value, projected: value);
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(content_review_queue_screen:150-151)');
      expect(find.text('Goblet Squat'), findsOneWidget);
      expect(find.text('AI confidence 80%'), findsOneWidget);
      expect(find.text('CERTIFICATION'), findsOneWidget);
      expect(find.text('0/100'), findsNWidgets(2));
      expect(notFinite(), isNotEmpty);
      expect(
          notFinite(),
          everyElement(allOf(
              anyOf(contains('overall_pct'), contains('projected_pct')),
              contains('$value'))));
      await close(t);
    });
  }

  testWidgets(
      'THE defect: numeric strings are their numbers ("87" -> AI confidence '
      '87%; "40" / "75.6" -> 40/100, 75/100), nothing recorded', (t) async {
    await open(t, confidence: '87', overall: '40', projected: '75.6');
    expect(t.takeException(), isNull);
    expect(find.text('AI confidence 87%'), findsOneWidget);
    expect(find.text('40/100'), findsOneWidget);
    expect(find.text('75/100'), findsOneWidget);
    expect(notFinite(), isEmpty);
    await close(t);
  });

  testWidgets('CONTROL: numbers, as before (87.9 -> 87%; 0 -> 0/100)',
      (t) async {
    await open(t, confidence: 87.9, overall: 0, projected: 75);
    expect(t.takeException(), isNull);
    expect(find.text('AI confidence 87%'), findsOneWidget);
    expect(find.text('0/100'), findsOneWidget);
    expect(find.text('75/100'), findsOneWidget);
    expect(notFinite(), isEmpty);
    await close(t);
  });

  testWidgets('CONTROL: nulls, as before ("no confidence"; 0/100)', (t) async {
    await open(t);
    expect(t.takeException(), isNull);
    expect(find.text('no confidence'), findsOneWidget);
    expect(find.text('0/100'), findsNWidgets(2));
    expect(notFinite(), isEmpty);
    await close(t);
  });
}
