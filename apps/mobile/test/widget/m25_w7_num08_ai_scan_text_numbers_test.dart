import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/ai_scan_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fit_matrix.dart';
import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 25 · W7 · NUM-08 (REVIEW_I4_NUMERIC §1), the food-scan part.
//
// `analyze-food-image` returns the model's parsed JSON unchecked, and
// `_parse` read every number `as num?`. A model that answers a number as a
// string ("640", "high") threw a TypeError inside `_parse`: the WHOLE scan
// was lost to "Couldn't analyze that description", although `_Estimate`
// already says which value is missing when one is. Now each value is read
// with `finiteNumberOrNull`: a numeric string is its number, anything else is
// that value missing (recorded), and the existing missing-value path speaks.
//
// MOCKED: the analyze-food-image function (support/row_checking_postgrest.dart
// for everything else), a signed-in member.
// HOW TO SEE IT FAIL: ai_scan_view.dart from
// cplus-run/mission25/impl/W7/before/ (logs/NUM-08_before.log).

const _uid = '00000000-0000-4000-8000-0000000a1308';

const _whole = <String, Object?>{
  'name': 'Chicken, rice and mixed greens',
  'calories': 640,
  'protein_g': 45,
  'carbs_g': 60,
  'fat_g': 18,
  'confidence': 88,
  'items': [
    {'name': 'Grilled chicken breast', 'calories': 280},
    {'name': 'Steamed rice', 'calories': 360},
  ],
};

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  Map<String, Object?> result = _whole;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!request.url.path.endsWith('/analyze-food-image')) {
      return super.send(request);
    }
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode({'result': result}))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  final reported = <AppFailure>[];
  final accepted = <ScanResult>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server
      ..reset()
      ..result = _whole;
    reported.clear();
    accepted.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> analyse(WidgetTester t) async {
    fitWindow(t, 400, 2400, 1);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AiScanView(
            onAccept: accepted.add, mealType: 'Lunch', onSearchInstead: () {}),
      ),
    ));
    await t.pump();
    await t.enterText(find.byType(TextField), 'chicken salad');
    await t.testTextInput.receiveAction(TextInputAction.send);
    await t.pump();
    await pumpUntil(
        t,
        () =>
            find.text('Retake').evaluate().isNotEmpty ||
            find.textContaining("Couldn't").evaluate().isNotEmpty,
        what: 'the result stage or a failure notice');
    await t.pumpAndSettle();
  }

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  testWidgets(
      'THE defect: every number sent as a numeric string is read as that '
      'number; the scan is shown and saved', (t) async {
    server.result = {
      ..._whole,
      'calories': '640',
      'protein_g': '45',
      'carbs_g': '60',
      'fat_g': '18.5',
      'confidence': '88',
      'items': [
        {'name': 'Grilled chicken breast', 'calories': '280'},
        {'name': 'Steamed rice', 'calories': 360},
      ],
    };
    await analyse(t);
    expect(find.textContaining("Couldn't analyze"), findsNothing,
        reason: 'NUM-08: "640" as num? threw and lost the whole scan');
    expect(find.text('640 kcal'), findsOneWidget);
    expect(find.text('88% match'), findsOneWidget);
    expect(find.text('280 kcal'), findsOneWidget);
    expect(find.textContaining('ot known'), findsNothing);
    await t.tap(find.text('Save to lunch'));
    final r = accepted.single;
    expect([r.calories, r.protein, r.carbs, r.fat], [640, 45, 60, 18.5]);
    expect(r.confidence, 88);
    expect(reported, isEmpty, reason: 'a numeric string is no failure');
  });

  testWidgets(
      'THE defect: a confidence that is not a number ("high") is a confidence '
      'not known (recorded); the meal still saves', (t) async {
    server.result = {..._whole, 'confidence': 'high'};
    await analyse(t);
    expect(find.textContaining("Couldn't analyze"), findsNothing,
        reason: 'NUM-08: "high" as num? threw and lost the whole scan');
    expect(find.text('Match not known'), findsOneWidget,
        reason: 'the existing words for a missing confidence');
    expect(find.text('640 kcal'), findsOneWidget);
    await t.tap(find.text('Save to lunch'));
    expect(accepted.single.confidence, isNull);
    expect(notFinite(), hasLength(1));
    expect(notFinite().single, contains('analyze-food-image.confidence'));
    expect(notFinite().single, contains('high'));
    expect(reported.map((f) => f.origin), ['finiteNumberOrNull']);
  });

  testWidgets(
      'THE defect: calories that are not a number ("NaN") are calories not '
      'known, said by the existing words, and nothing is saved', (t) async {
    server.result = {..._whole, 'calories': 'NaN'};
    await analyse(t);
    expect(find.textContaining("Couldn't analyze"), findsNothing,
        reason: 'NUM-08: "NaN" as num? threw and lost the whole scan');
    expect(find.text('Calories not known'), findsOneWidget);
    expect(find.text('45g'), findsOneWidget, reason: 'what it gave is kept');
    await t.tap(find.text('Save to lunch'), warnIfMissed: false);
    await t.pump();
    expect(accepted, isEmpty);
    expect(reported.map((f) => f.origin),
        ['finiteNumberOrNull', 'nutrition.scan.incomplete']);
    expect(notFinite().single, contains('analyze-food-image.calories'));
  });

  testWidgets(
      "THE defect: a component's calories as text ('lots') are that "
      "component's calories not known; the meal's own total still saves",
      (t) async {
    server.result = {
      ..._whole,
      'items': [
        {'name': 'Chicken', 'calories': 'lots'},
        {'name': 'Rice', 'calories': 360},
      ],
    };
    await analyse(t);
    expect(find.textContaining("Couldn't analyze"), findsNothing);
    expect(find.text('kcal not known'), findsOneWidget);
    expect(find.text('360 kcal'), findsOneWidget);
    await t.tap(find.text('Save to lunch'));
    expect(accepted.single.calories, 640);
    expect(notFinite().single, contains('analyze-food-image.items.calories'));
  });

  testWidgets('CONTROL: an all-number answer is read exactly as before',
      (t) async {
    await analyse(t);
    expect(find.text('640 kcal'), findsOneWidget);
    expect(find.text('88% match'), findsOneWidget);
    await t.tap(find.text('Save to lunch'));
    final r = accepted.single;
    expect([r.calories, r.protein, r.carbs, r.fat], [640, 45, 60, 18]);
    expect(reported, isEmpty);
  });
}
