import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/mie_debugger_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 26 · W1 · TIDY2-N1 (sibling of REVIEW_W7 N6, which M25 TIDY2 fixed
// in Coach Copilot): the MIE debugger's decision trace read the engine's
// `volume_factor` `as num?` (mie_debugger_screen.dart:175). `generate_workout`
// answers engine JSON: a value sent as a string ("1.1", "high", or
// PostgREST's "NaN" / "Infinity" / "-Infinity" for a non-finite `numeric`) or
// any other non-number threw a TypeError in build, and the whole trace was
// lost. Now it is read with `finiteNumberOrNull`, as Copilot's is: a numeric
// string is its number; anything else is the site's existing missing value
// (`?? 1.0`, "Volume factor 1.00"), recorded. A JSON number is read exactly as
// before.
//
// MOCKED: PostgREST (`generate_workout`) and a signed-in admin whose role is
// confirmed (support/row_checking_postgrest.dart).
// HOW TO SEE IT FAIL: mie_debugger_screen.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TIDY2N1_before.log).

const _uid = '00000000-0000-4000-8000-00000000d1b6';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// The `generate_workout` answer.
  Map<String, Object?> trace = const {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rpc/generate_workout')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(trace))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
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

  /// Generates a trace whose `volume_factor` is [volume] ([absent]: the key
  /// is not sent).
  Future<void> generate(WidgetTester t, Object? volume,
      {bool absent = false}) async {
    server.trace = {
      'trace_id': 'a1b2c3d4-0000-4000-8000-000000000001',
      'rules_triggered': ['recovery_below_80_reduces_volume'],
      'trace': [
        {'name': 'Goblet squat', 'decision': 'accepted', 'score': 80},
      ],
      if (!absent) 'volume_factor': volume,
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'admin'}),
      ],
      child: const MaterialApp(home: MieDebuggerScreen()),
    ));
    await settle(t);
    await t.tap(find.text('Generate & trace'));
    await settle(t);
  }

  /// The trace was built: its header and its candidate are shown.
  void expectTraceShown(WidgetTester t, String volumeText) {
    expect(find.text('DECISION TRACE'), findsOneWidget,
        reason: 'the trace was lost (a TypeError in build)');
    expect(find.text('Goblet squat'), findsOneWidget);
    expect(find.text(volumeText), findsOneWidget);
  }

  for (final (name, value) in [
    ('the string "high"', 'high' as Object),
    ('PostgREST\'s "NaN"', 'NaN'),
    ('PostgREST\'s "Infinity"', 'Infinity'),
    ('PostgREST\'s "-Infinity"', '-Infinity'),
    ('a bool (true)', true),
  ]) {
    testWidgets(
        'THE defect: a volume_factor that is $name is the existing missing '
        'value ("Volume factor 1.00", recorded); the trace builds', (t) async {
      await generate(t, value);
      expect(t.takeException(), isNull,
          reason: 'TIDY2-N1: $value as num? threw in build '
              '(mie_debugger_screen:175)');
      expectTraceShown(t, 'Volume factor 1.00');
      expect(notFinite(), isNotEmpty,
          reason: 'an unreadable value is recorded');
      expect(
          notFinite(),
          everyElement(allOf(
              contains('generate_workout.volume_factor'), contains('$value'))));
    });
  }

  testWidgets(
      'THE defect: a numeric string "1.1" is 1.1 ("Volume factor 1.10"), '
      'nothing recorded', (t) async {
    await generate(t, '1.1');
    expect(t.takeException(), isNull);
    expectTraceShown(t, 'Volume factor 1.10');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: 0.85 is "Volume factor 0.85  (recovery reduction)"',
      (t) async {
    await generate(t, 0.85);
    expectTraceShown(t, 'Volume factor 0.85  (recovery reduction)');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: 0 is "Volume factor 0.00  (recovery reduction)"',
      (t) async {
    await generate(t, 0);
    expectTraceShown(t, 'Volume factor 0.00  (recovery reduction)');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: 1.2 is "Volume factor 1.20"', (t) async {
    await generate(t, 1.2);
    expectTraceShown(t, 'Volume factor 1.20');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: a null volume_factor is "Volume factor 1.00"',
      (t) async {
    await generate(t, null);
    expectTraceShown(t, 'Volume factor 1.00');
    expect(notFinite(), isEmpty);
  });

  testWidgets('CONTROL: no volume_factor is "Volume factor 1.00"', (t) async {
    await generate(t, null, absent: true);
    expectTraceShown(t, 'Volume factor 1.00');
    expect(notFinite(), isEmpty);
  });
}
