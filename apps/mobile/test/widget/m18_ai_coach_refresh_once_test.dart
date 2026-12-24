import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_owner_server.dart';

// M18 AW-4 · each AI Coach card's "↻" link stayed live while its generation
// was in flight (the link is drawn by whether the card HAS a result, not by
// whether it is loading): a second tap sent a second `ai-coaching-engine` call
// and the last answer won. The cards' own Try again already starts with
// `if (_loading) return;`. The harness (MemberOwnerServer, the seed) is the
// one `ai_coach_cards_say_generate_failure_test.dart` uses.

late MemberOwnerServer _server;
final _reported = <AppFailure>[];

const _engine = 'ai-coaching-engine';

String _today() => DateTime.now().toIso8601String().substring(0, 10);

void _seed() {
  for (final (m, tag) in [(memberA, 'A'), (memberB, 'B')]) {
    // A brief today and a recent review: those cards would otherwise
    // generate on open, and every POST counted here must be the card's own.
    _server.answers['ai_insights:daily_insight:$m'] = {
      'title': '$tag brief title',
      'body': '$tag brief body',
      'data': {}
    };
    _server.answers['ai_reviews:$m'] = {
      'summary': '$tag weekly summary',
      'period_end': _today(),
      'metrics': {}
    };
    _server.answers['ai_goal_predictions:$m'] = {
      'summary': '$tag prediction summary',
      'projected_date': '2027-03-01'
    };
    _server.answers['ai_insights:meal_suggestion:$m'] = {
      'data': {
        'meals': [
          {'name': '$tag oats bowl', 'calories': 400}
        ]
      }
    };
    _server.answers['ai_insights:progress:$m'] = {
      'title': '$tag progress title',
      'body': '$tag progress body'
    };
    _server.answers['ai_insights:risk:$m'] = {
      'body': '$tag risk body',
      'data': {'plateau_risk': 10, 'churn_risk': 20, 'injury_risk': 30}
    };
    _server.functions['$_engine:$m'] = {
      'result': {
        'meals': [
          {'name': 'generated meal', 'calories': 500}
        ],
        'title': 'generated title',
        'body': 'generated body',
        'summary': 'generated summary',
        'plateau_risk': 1,
        'churn_risk': 2,
        'injury_risk': 3,
      }
    };
  }
}

Future<void> _settle(WidgetTester t, [int n = 10]) async {
  for (var i = 0; i < n; i++) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _as(WidgetTester t, String uid) async {
  await t.runAsync(() => signInAs(uid));
  expect(Supabase.instance.client.auth.currentUser?.id, uid, reason: 'premise');
}

Future<void> _pumpScreen(WidgetTester t) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(900, 9000);
  addTearDown(t.view.reset);
  await t.pumpWidget(
      const ProviderScope(child: MaterialApp(home: AICoachScreen())));
  await _settle(t);
}

Future<void> _close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 6));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _server = MemberOwnerServer();
    await initTwoMemberSupabase(_server);
  });

  setUp(() {
    _server.reset();
    _seed();
    _reported.clear();
    setFailureSink(_reported.add);
  });
  tearDown(resetFailureSink);

  for (final link in const [
    '↻ Refresh brief',
    '↻ New review',
    '↻ Re-predict',
    '↻ New ideas',
    '↻ Refresh',
    '↻ Re-assess',
  ]) {
    testWidgets('"$link" tapped twice while generating: ONE engine call',
        (t) async {
      await _as(t, memberA);
      await _pumpScreen(t);
      expect(find.text(link), findsOneWidget, reason: 'premise');
      final key = 'POST $_engine:$memberA';
      final gate = holdOn(_server, key);
      await t.tap(find.text(link));
      await _settle(t, 3);
      await t.tap(find.text(link), warnIfMissed: false);
      await _settle(t, 3);
      expect(_server.of('POST', _engine, by: memberA), hasLength(1));
      _server.holds.remove(key);
      gate.complete();
      await _settle(t);
      await _close(t);
    });
  }
}
