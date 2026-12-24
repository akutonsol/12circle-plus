import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · W7 · NUM-08 (REVIEW_I4_NUMERIC §1), the AI coach part.
//
// `ai-coaching-engine` stores the model's fields raw in `ai_insights.data`
// (and the review, prediction and meal answers likewise), and the Copilot
// outlook is engine JSON. Every number was read `as num?`: a field answered as
// a string ("+5", "450", "high") threw a TypeError in build, and the card (or
// the workout banner's provider) was lost. Now each is read with
// `finiteNumberOrNull`: a numeric string is its number, anything else is the
// site's existing missing value (`?? 0` / not shown), recorded. A finite JSON
// number is read exactly as before, int as int (the review's weight and the
// prediction's pace print the number itself).
//
// NOT changed (OWNER): what a card should say for a value that is not a
// number. The existing missing value stands in: 0 for a risk (shown "0%"),
// the outlook's progress/confidence ("0%"), a macro ("0g"); the brief's
// confidence chip still prints the raw value ("Confidence high%").
//
// MOCKED: PostgREST (ai_* reads, the predict_client / get_client_assessment
// RPCs) and Functions (generate answers 500, so nothing is generated), a
// signed-in member/coach (support/row_checking_postgrest.dart).
// HOW TO SEE IT FAIL: ai_coach_screen.dart, coach_copilot_screen.dart and
// workout_provider.dart from cplus-run/mission25/impl/W7/before/
// (logs/NUM-08_before.log).

const _uid = '00000000-0000-4000-8000-0000000a2308';
const _clientId = '00000000-0000-4000-8000-0000000c2308';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// `ai_insights` rows by `type`.
  final insights = <String, Map<String, Object?>>{};
  Map<String, Object?>? outlook;

  void clear() {
    reset();
    insights.clear();
    outlook = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.contains('/functions/v1/')) {
      return _answer(request, 500, {'error': 'unavailable'});
    }
    if (path.endsWith('/rpc/predict_client')) {
      return _answer(request, 200, outlook);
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
    if (request.method == 'GET' && path.endsWith('/ai_insights')) {
      final type =
          (request.url.queryParameters['type'] ?? '').replaceFirst('eq.', '');
      final single =
          request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
      final row = insights[type];
      return _answer(request, 200, single ? row : (row == null ? [] : [row]));
    }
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
    server.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  /// Today's brief and a fresh weekly review, so neither card generates.
  void seed({
    Map<String, Object?> brief = const {},
    Map<String, Object?> metrics = const {},
  }) {
    server.insights['daily_insight'] = {
      'id': 'i1',
      'title': 'Brief title',
      'body': 'Brief body',
      'data': brief,
    };
    final today = DateTime.now();
    server.reads['ai_reviews'] = {
      'id': 'r1',
      'summary': 'Review summary',
      'period_end':
          DateTime(today.year, today.month, today.day).toIso8601String(),
      'metrics': metrics,
    };
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump();
    }
  }

  Future<void> pumpCoach(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 6000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: AICoachScreen())));
    await settle(t);
  }

  Future<void> drain(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  group('AI coach cards', () {
    testWidgets(
        'THE defect: the brief\'s intensity_delta "+5" is +5; a confidence '
        '"high" is no number (recorded); the card builds', (t) async {
      seed(brief: {'intensity_delta': '+5', 'confidence': 'high'});
      await pumpCoach(t);
      expect(t.takeException(), isNull,
          reason: 'NUM-08: "+5" as num? threw in build (ai_coach_screen:636)');
      expect(find.text('Intensity +5%'), findsOneWidget);
      expect(find.text('Brief title'), findsOneWidget);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(contains('ai_insights.data.confidence i1')));
      await drain(t);
    });

    testWidgets(
        'THE defect: an intensity_delta "high" is the existing no-change (no '
        'chip), recorded', (t) async {
      seed(brief: {'intensity_delta': 'high'});
      await pumpCoach(t);
      expect(t.takeException(), isNull);
      expect(find.textContaining('Intensity'), findsNothing);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(contains('ai_insights.data.intensity_delta i1')));
      await drain(t);
    });

    testWidgets('CONTROL: numbers in the brief are read as before', (t) async {
      seed(brief: {'intensity_delta': -10, 'confidence': 40});
      await pumpCoach(t);
      expect(find.text('Intensity -10%'), findsOneWidget);
      expect(find.text('Confidence 40%'), findsOneWidget);
      expect(reported, isEmpty);
      await drain(t);
    });

    testWidgets(
        'THE defect: the weekly review\'s weight_change "-1.5" is -1.5; the '
        'card builds', (t) async {
      seed(metrics: {'weight_change': '-1.5'});
      await pumpCoach(t);
      expect(t.takeException(), isNull,
          reason: 'NUM-08: "-1.5" as num? threw in build (:820)');
      expect(find.text('-1.5'), findsOneWidget);
      expect(find.text('Review summary'), findsOneWidget);
      expect(reported, isEmpty);
      await drain(t);
    });

    testWidgets(
        'THE defect: a weight_change "lots" is no weight stat (recorded)',
        (t) async {
      seed(metrics: {'weight_change': 'lots'});
      await pumpCoach(t);
      expect(t.takeException(), isNull);
      expect(find.text('WEIGHT'), findsNothing);
      expect(find.text('Review summary'), findsOneWidget);
      expect(notFinite(),
          everyElement(contains('ai_reviews.metrics.weight_change r1')));
      expect(notFinite(), isNotEmpty);
      await drain(t);
    });

    testWidgets(
        'CONTROL: a whole-number weight_change prints as the number it is '
        '(+2, not +2.0)', (t) async {
      seed(metrics: {'weight_change': 2});
      await pumpCoach(t);
      expect(find.text('+2'), findsOneWidget);
      expect(reported, isEmpty);
      await drain(t);
    });

    testWidgets(
        'THE defect: the prediction\'s pace "0.5" is 0.5 and a confidence '
        '"high" is not shown (recorded); the card builds', (t) async {
      seed();
      server.reads['ai_goal_predictions'] = {
        'id': 'p1',
        'current_pace': '0.5',
        'confidence': 'high',
        'projected_date': '2027-03-01',
        'summary': 'Prediction summary',
      };
      await pumpCoach(t);
      expect(t.takeException(), isNull,
          reason: 'NUM-08: "0.5" as num? threw in build (:905)');
      expect(find.text('0.5/wk'), findsOneWidget);
      expect(find.text('2027-03-01'), findsOneWidget);
      expect(find.textContaining('Confidence:'), findsNothing);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(contains('ai_goal_predictions.confidence p1')));
      await drain(t);
    });

    testWidgets('CONTROL: a numeric prediction is read as before', (t) async {
      seed();
      server.reads['ai_goal_predictions'] = {
        'id': 'p1',
        'current_pace': -1,
        'confidence': 79.6,
        'projected_date': '2027-03-01',
      };
      await pumpCoach(t);
      expect(find.text('1/wk'), findsOneWidget);
      expect(find.text('Confidence: 80%'), findsOneWidget);
      expect(reported, isEmpty);
      await drain(t);
    });

    testWidgets(
        'THE defect (ai_coach_screen:1011): a meal idea\'s calories "450" is '
        '450 kcal; a macro "lots" is the existing 0 (recorded)', (t) async {
      seed();
      server.insights['meal_suggestion'] = {
        'id': 'm1',
        'data': {
          'meals': [
            {
              'name': 'Overnight oats',
              'calories': '450',
              'protein_g': '20',
              'carbs_g': 'lots',
              'fat_g': 10.4,
            },
          ],
        },
      };
      await pumpCoach(t);
      expect(t.takeException(), isNull,
          reason: 'NUM-08: "450" as num? threw in build (:1011)');
      expect(find.text('Overnight oats'), findsOneWidget);
      expect(find.text('450 kcal'), findsOneWidget);
      expect(find.text('P 20g · C 0g · F 10g'), findsOneWidget);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(contains('ai_insights.data.meals.carbs_g')));
      await drain(t);
    });

    testWidgets(
        'THE defect: risk values "70" and "high" are 70% and the existing 0% '
        '(recorded); the card builds', (t) async {
      seed();
      server.insights['risk'] = {
        'id': 'k1',
        'body': 'Risk body',
        'data': {'plateau_risk': '70', 'churn_risk': 'high', 'injury_risk': 10},
      };
      await pumpCoach(t);
      expect(t.takeException(), isNull,
          reason: 'NUM-08: "70" as num? threw in build (:1157)');
      expect(find.text('70%'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
      expect(find.text('10%'), findsOneWidget);
      expect(find.text('Risk body'), findsOneWidget);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(contains('ai_insights.data.churn_risk k1')));
      await drain(t);
    });
  });

  group('the workout banner (coachAdjustmentProvider)', () {
    Future<int?> delta(Object? value) async {
      server.insights['daily_insight'] = {
        'id': 'i1',
        'title': 'Brief',
        'body': '',
        'data': {'intensity_delta': value},
      };
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final sub = c.listen(coachAdjustmentProvider, (_, __) {});
      addTearDown(sub.close);
      final adj = await c.read(coachAdjustmentProvider.future);
      return adj?.intensityDelta;
    }

    test('THE defect: "+5" resolves to 5 (it threw)', () async {
      expect(await delta('+5'), 5,
          reason: 'NUM-08: workout_provider.dart:31 "+5" as num? threw');
      expect(reported, isEmpty);
    });

    test('THE defect: "high" resolves to the existing 0, recorded', () async {
      expect(await delta('high'), 0);
      expect(notFinite().single, contains('ai_insights.data.intensity_delta'));
    });

    test('CONTROL: a number is read as before (7.6 rounds to 8)', () async {
      expect(await delta(7.6), 8);
      expect(await delta(null), 0);
      expect(reported, isEmpty);
    });
  });

  group('Copilot client outlook', () {
    Future<void> pumpAndSelect(WidgetTester t) async {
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
    }

    Map<String, Object?> outlook(Object? progress, Object? confidence) => {
          'status': 'ok',
          'weeks_completed': 2,
          'duration_weeks': 8,
          'goal': {'progress_pct': progress, 'confidence': confidence},
          'plateau_risk': 'low',
          'injury_risk': {'general': 'low'},
          'recovery': {'trend': 'stable'},
          'alerts': [],
        };

    testWidgets(
        'THE defect: progress "25" and confidence "90" are 25% and 90%; the '
        'outlook builds', (t) async {
      server.outlook = outlook('25', '90');
      await pumpAndSelect(t);
      expect(t.takeException(), isNull,
          reason: 'NUM-08: "25" as num? threw in build '
              '(coach_copilot_screen:345)');
      expect(find.text('CLIENT OUTLOOK'), findsOneWidget);
      expect(find.text('25%'), findsOneWidget);
      expect(find.text('90%'), findsOneWidget);
      expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
    });

    testWidgets(
        'THE defect: a confidence "high" is the existing 0 (recorded); the '
        'outlook builds', (t) async {
      server.outlook = outlook(40, 'high');
      await pumpAndSelect(t);
      expect(t.takeException(), isNull);
      expect(find.text('40%'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(),
          everyElement(contains('predict_client.goal.confidence $_clientId')));
    });

    testWidgets('CONTROL: numbers are read as before (truncated)', (t) async {
      server.outlook = outlook(25.9, 90);
      await pumpAndSelect(t);
      expect(find.text('25%'), findsOneWidget);
      expect(find.text('90%'), findsOneWidget);
      expect(reported.where((f) => f.origin == 'finiteNumberOrNull'), isEmpty);
    });
  });
}
