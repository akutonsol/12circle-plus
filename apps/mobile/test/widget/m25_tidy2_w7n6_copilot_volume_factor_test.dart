import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · TIDY2 (REVIEW_W7 N6): the Copilot recommendation's
// `volume_factor`, the same class as W7's NUM-08.
//
// `generate_workout` answers engine JSON, and the recommendation read its
// `volume_factor` `as num?` (coach_copilot_screen.dart:537): a value sent as a
// string ("high", "1.1", or PostgREST's "NaN" for a non-finite `numeric`)
// threw a TypeError in build, and the recommendation was lost. Now it is read
// with `finiteNumberOrNull`, as NUM-08 did for the outlook (W7): a numeric
// string is its number, anything else is the site's existing missing value
// (`?? 1.0`, shown "Full"), recorded with the client id. A JSON number is
// read exactly as before.
//
// NOT changed (OWNER, with W7's NUM-08 item): what an unreadable value
// should show. The existing missing value stands in ("Full").
//
// MOCKED: PostgREST (get_client_assessment, generate_workout; predict_client
// answers null, so no outlook) and a signed-in coach
// (support/row_checking_postgrest.dart).
// HOW TO SEE IT FAIL: coach_copilot_screen.dart from
// cplus-run/mission25/impl/TIDY2/before/ (logs/W7N6_before.log).

const _uid = '00000000-0000-4000-8000-0000000a7d06';
const _clientId = '00000000-0000-4000-8000-0000000c7d06';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// The `generate_workout` answer; `volume_factor` left out when absent.
  Map<String, Object?> recommendation = const {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.contains('/functions/v1/')) {
      return _answer(request, 500, {'error': 'unavailable'});
    }
    if (path.endsWith('/rpc/generate_workout')) {
      return _answer(request, 200, recommendation);
    }
    if (path.endsWith('/rpc/predict_client')) {
      return _answer(request, 200, null);
    }
    if (path.endsWith('/rpc/get_client_assessment')) {
      return _answer(request, 200, [
        {
          'client_id': _clientId,
          'has_assessment': true,
          'fitness_goal': 'lose_fat',
          'experience_level': 'Beginner',
          'training_location': 'home',
          'has_injuries': false,
          'injury_locations': '',
        },
      ]);
    }
    if (path.contains('/rpc/')) return _answer(request, 200, []);
    return super.send(request);
  }

  http.StreamedResponse _answer(http.BaseRequest r, int status, Object? body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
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
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump();
    }
  }

  /// Picks the client and generates, with [volume] as `volume_factor`
  /// ([absent]: the key is not sent).
  Future<void> generate(WidgetTester t, Object? volume,
      {bool absent = false}) async {
    server.recommendation = {
      'selected': [
        {'name': 'Goblet squat', 'score': 80, 'pattern': 'squat'},
      ],
      'trace': [],
      if (!absent) 'volume_factor': volume,
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachClientsProvider.overrideWith((ref) async => [
              {'id': _clientId, 'first_name': 'Jordan', 'last_name': 'Test'},
            ]),
      ],
      child: const MaterialApp(home: CoachCopilotScreen()),
    ));
    await settle(t);
    await t.tap(find.text('Jordan Test'));
    await settle(t);
    await t.tap(find.text('Generate recommendation'));
    await settle(t);
  }

  testWidgets(
      'THE defect: a volume_factor "high" is the existing missing value '
      '("Full", recorded); the recommendation builds', (t) async {
    await generate(t, 'high');
    expect(t.takeException(), isNull,
        reason: 'REVIEW_W7 N6: "high" as num? threw in build '
            '(coach_copilot_screen:537)');
    expect(find.text('Goblet squat'), findsOneWidget);
    expect(find.text('VOLUME'), findsOneWidget);
    expect(find.text('Full'), findsOneWidget);
    expect(notFinite(), hasLength(greaterThanOrEqualTo(1)));
    expect(
        notFinite(),
        everyElement(allOf(
            contains('generate_workout.volume_factor $_clientId'),
            contains('high'))));
  });

  testWidgets(
      'THE defect: PostgREST\'s "NaN" is the existing missing value ("Full", '
      'recorded)', (t) async {
    await generate(t, 'NaN');
    expect(t.takeException(), isNull);
    expect(find.text('Goblet squat'), findsOneWidget);
    expect(find.text('Full'), findsOneWidget);
    expect(notFinite(), isNotEmpty);
    expect(notFinite(),
        everyElement(contains('generate_workout.volume_factor $_clientId')));
  });

  testWidgets(
      'THE defect: a numeric string "0.85" is 0.85 ("-15%"), nothing '
      'recorded', (t) async {
    await generate(t, '0.85');
    expect(t.takeException(), isNull);
    expect(find.text('-15%'), findsOneWidget);
    expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
  });

  testWidgets('CONTROL: 0.85 is "-15%", as before', (t) async {
    await generate(t, 0.85);
    expect(find.text('-15%'), findsOneWidget);
    expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
  });

  testWidgets('CONTROL: 1.1 is "+10%", as before', (t) async {
    await generate(t, 1.1);
    expect(find.text('+10%'), findsOneWidget);
    expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
  });

  testWidgets('CONTROL: 1 (an int) is "Full", as before', (t) async {
    await generate(t, 1);
    expect(find.text('Full'), findsOneWidget);
    expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
  });

  testWidgets('CONTROL: no volume_factor is "Full", as before', (t) async {
    await generate(t, null, absent: true);
    expect(find.text('Full'), findsOneWidget);
    expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
  });

  testWidgets('CONTROL: a null volume_factor is "Full", as before', (t) async {
    await generate(t, null);
    expect(find.text('Full'), findsOneWidget);
    expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
  });
}
