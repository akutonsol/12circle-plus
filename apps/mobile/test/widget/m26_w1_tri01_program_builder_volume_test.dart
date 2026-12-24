import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/presentation/dynamic_program_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import '../support/row_checking_postgrest.dart';

// Mission 26 · W1 · M26-TRI-01 (TRIAGE_M26 §5), Program Builder's part: the
// week timeline read each week's `volume_multiplier` from `plan_program`'s
// JSON `as num?` (dynamic_program_builder_screen.dart:391). A value sent as a
// string ("1.1", "high", or PostgREST's "NaN" for a non-finite `numeric`) or
// any other non-number threw a TypeError in build: the coach's whole plan
// preview was lost. It is now read with `finiteNumberOrNull` (the NUM-08 /
// TIDY2 convention): a numeric string is its number, anything else the
// site's existing default (`?? 1.0`, drawn "×1.0"), recorded. A JSON number
// is read exactly as before.
//
// Harness: the real screen over the real CoachProgramService and the
// row-checking PostgREST, signed in as a coach (m24_nf02's). MOCKED.
// HOW TO SEE IT FAIL: dynamic_program_builder_screen.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI01_before.log).

const _uid = '00000000-0000-4000-8000-0000000c2601';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Week 1's `volume_multiplier` ([absent]: not sent).
  Object? volume;
  bool absent = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rest/v1/rpc/plan_program')) {
      final plan = {
        'mesocycles': [
          {
            'name': 'Accumulation',
            'weeks': [1, 2],
            'volume_target': 1.0,
            'intensity_target': 7
          }
        ],
        'weeks': [
          {
            'week': 1,
            'phase': 'Accumulation',
            if (!absent) 'volume_multiplier': volume,
            'intensity': 7,
          },
          {
            'week': 2,
            'phase': 'Deload',
            'volume_multiplier': 0.6,
            'intensity': 6,
            'is_deload': true,
          },
        ],
      };
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(plan))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server
      ..reset()
      ..volume = null
      ..absent = false;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  Future<void> plan(WidgetTester t, Object? volume,
      {bool absent = false}) async {
    server
      ..volume = volume
      ..absent = absent;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
            id: _uid,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '2026-11-01T00:00:00Z')),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachProgramServiceProvider.overrideWithValue(CoachProgramService()),
        myProgramsProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: DynamicProgramBuilderScreen()),
    ));
    await settle(t);
    await t.tap(find.text('Plan program'));
    await settle(t);
  }

  /// The plan preview was built: the timeline's two weeks are drawn.
  void expectTimeline(WidgetTester t, String week1) {
    expect(find.text('WEEK TIMELINE'), findsOneWidget,
        reason: 'the plan preview was lost (a TypeError in build)');
    expect(find.text('W1'), findsOneWidget);
    expect(find.text('W2'), findsOneWidget);
    expect(find.text(week1), findsOneWidget);
    expect(find.text('×0.6'), findsOneWidget, reason: 'week 2, as before');
  }

  for (final (name, value) in [
    ('the string "high"', 'high' as Object),
    ('PostgREST\'s "NaN"', 'NaN'),
    ('PostgREST\'s "Infinity"', 'Infinity'),
    ('a bool (true)', true),
  ]) {
    testWidgets(
        'THE defect: a volume_multiplier that is $name is the existing '
        'default (×1.0, recorded); the plan builds', (t) async {
      await plan(t, value);
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(dynamic_program_builder_screen:391)');
      expectTimeline(t, '×1.0');
      expect(notFinite(), isNotEmpty);
      expect(
          notFinite(),
          everyElement(
              allOf(contains('volume_multiplier'), contains('$value'))));
    });
  }

  testWidgets(
      'THE defect: a numeric string "1.1" is 1.1 (×1.1), nothing recorded',
      (t) async {
    await plan(t, '1.1');
    expect(t.takeException(), isNull);
    expectTimeline(t, '×1.1');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: 1.15 is ×1.15, as before', (t) async {
    await plan(t, 1.15);
    expectTimeline(t, '×1.15');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: 0 is ×0.0, as before', (t) async {
    await plan(t, 0);
    expectTimeline(t, '×0.0');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: a null volume_multiplier is ×1.0, as before',
      (t) async {
    await plan(t, null);
    expectTimeline(t, '×1.0');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: no volume_multiplier is ×1.0, as before', (t) async {
    await plan(t, null, absent: true);
    expectTimeline(t, '×1.0');
    expect(notFinite(), isEmpty);
  });
}
