import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 17 · CC-1 · the coach's Weekly Review and Continuous Coaching said
// something else when a request failed, or nothing at all.
//
// coach_program_service.dart swallowed every failure of the communication and
// continuous-coaching calls (`catch (_) { return null; }` / `false`), unrecorded,
// and the screens read the null as an answer:
//  * Weekly Review: a failed create_weekly_review (offline, or refused — 231
//    raises 42501 for a coach no longer entitled to the client) was told
//    "No feedback for week N (or apply migration 096)." — the RPC's own
//    'no_feedback' answer is a different thing;
//  * Continuous Coaching: when the feedback saved but evaluate_week failed,
//    the spinner stopped and nothing was said; a failed regenerate_program was
//    "Regeneration unavailable — apply migration 094.".
// Now a failed build or regeneration says it failed, a failed evaluation says
// the feedback was saved but the evaluation did not load, and every one of
// these failures is recorded. The RPCs' own answers ('no_feedback', 'applied',
// …) read as before. predictClient / recordPrediction are NOT changed: their
// swallow is the recorded SEC-R3 / Wave 3B-4 blocker awaiting the owner.
//
// Harness: the real screens, signed in as a coach (role gate open), over the
// row-checking PostgREST extended to answer RPCs and the Edge Function by name.
// MOCKED. HOW TO SEE IT FAIL: the three files from
// cplus-run/mission17/before_copies/cc1/ (failfirst/m17_cc1_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000cc001';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// RPC / function / table name → body answered (200). Absent → `{}`.
  final answers = <String, Object?>{};

  /// Names answered 500.
  final failing = <String>{};
  final calls = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final path = request.url.path;
    final name = path.split('/').last;
    final handled = path.contains('/rest/v1/rpc/') ||
        path.contains('/functions/v1/') ||
        (name == 'weekly_feedback' && request.method != 'GET');
    if (!handled) return super.send(request);
    calls.add(name);
    if (failing.contains(name)) {
      return Future.value(_json(
          {'message': 'refused', 'code': '42501', 'error': 'refused'},
          500,
          request));
    }
    if (name == 'weekly_feedback' ||
        name == 'update_communication' ||
        name == 'send_communication') {
      return Future.value(
          http.StreamedResponse(const Stream.empty(), 204, request: request));
    }
    return Future.value(_json(answers[name] ?? const {}, 200, request));
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  final server = _Server();
  final failures = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server
      ..reset()
      ..answers.clear()
      ..failing.clear()
      ..calls.clear();
    server.reads['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': _uid},
    ];
    failures.clear();
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => failures.map((f) => f.origin);

  Future<void> pump(WidgetTester t, Widget screen) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
          id: _uid,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-11-01T00:00:00Z',
        )),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachClientsProvider.overrideWith((ref) async => [
              {'id': 'c1', 'first_name': 'Sam'},
            ]),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tapAndSettle(WidgetTester t, String text) async {
    await t.tap(find.text(text));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
      // The Edge Function client answers on the real event loop.
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  group('Weekly Review', () {
    const okBrief = {
      'status': 'ok',
      'communication_id': 'comm-1',
      'client_name': 'Sam',
      'week': 1,
      'week_summary': {'completion': 90},
    };

    Future<void> generate(WidgetTester t) async {
      await pump(t, const WeeklyReviewScreen());
      expect(find.text('Strength block'), findsOneWidget, reason: 'premise');
      await tapAndSettle(t, 'Strength block');
      await tapAndSettle(t, 'Sam');
      await tapAndSettle(t, 'Generate review');
    }

    testWidgets('a failed build is said — not "No feedback for week 1"',
        (t) async {
      server.failing.add('create_weekly_review');
      await generate(t);
      expect(server.calls, contains('create_weekly_review'), reason: 'premise');
      expect(find.textContaining('No feedback for week 1'), findsNothing,
          reason: 'THE defect: a failed request read as "no feedback"');
      expect(find.text("Couldn't build the week 1 review. Try again."),
          findsOneWidget);
      expect(origins(), contains('CoachProgramService.createWeeklyReview'));
    });

    testWidgets('control: the RPC\'s own "no_feedback" reads as before',
        (t) async {
      server.answers['create_weekly_review'] = {
        'status': 'no_feedback',
        'week': 1
      };
      await generate(t);
      expect(find.text('No feedback for week 1 (or apply migration 096).'),
          findsOneWidget);
      expect(failures, isEmpty);
    });

    testWidgets('a failed AI draft is recorded (the brief is still shown)',
        (t) async {
      server.answers['create_weekly_review'] = okBrief;
      server.failing.add('generate-communication');
      await generate(t);
      expect(find.text('GROUNDING BRIEF (deterministic)'), findsOneWidget);
      expect(origins(), contains('CoachProgramService.generateCommunication'),
          reason: 'THE defect: swallowed, unrecorded');
    });

    testWidgets('a failed save is recorded (and nothing is sent, as before)',
        (t) async {
      server.answers['create_weekly_review'] = okBrief;
      server.answers['generate-communication'] = {
        'client_text': 'Great week',
        'coach_text': 'On track'
      };
      server.failing.add('update_communication');
      await generate(t);
      await tapAndSettle(t, 'Send to client');
      expect(
          find.text(
              "Your edits weren't saved, so nothing was sent. Try again."),
          findsOneWidget);
      expect(server.calls, isNot(contains('send_communication')));
      expect(origins(), contains('CoachProgramService.updateCommunication'),
          reason: 'THE defect: swallowed, unrecorded');
    });

    testWidgets('a failed send is recorded ("Send failed.", as before)',
        (t) async {
      server.answers['create_weekly_review'] = okBrief;
      server.answers['generate-communication'] = {
        'client_text': 'Great week',
        'coach_text': 'On track'
      };
      server.failing.add('send_communication');
      await generate(t);
      await tapAndSettle(t, 'Send to client');
      expect(find.text('Send failed.'), findsOneWidget);
      expect(origins(), contains('CoachProgramService.sendCommunication'),
          reason: 'THE defect: swallowed, unrecorded');
    });

    testWidgets('control: drafted, saved and sent — "Sent to client ✓"',
        (t) async {
      server.answers['create_weekly_review'] = okBrief;
      server.answers['generate-communication'] = {
        'client_text': 'Great week',
        'coach_text': 'On track'
      };
      await generate(t);
      await tapAndSettle(t, 'Send to client');
      expect(find.text('Sent to client ✓'), findsOneWidget);
      expect(failures, isEmpty);
    });
  });

  group('Continuous Coaching', () {
    const reduce = {
      'action': 'REDUCE_VOLUME',
      'reason': 'Recovery is low',
      'needs_approval': false,
      'coaching_mode': 'auto',
      'affected_weeks': [2, 8],
      'rules_triggered': ['R-recovery'],
    };

    Future<void> evaluate(WidgetTester t) async {
      await pump(t, const ContinuousCoachingScreen());
      expect(find.text('Strength block'), findsOneWidget, reason: 'premise');
      await tapAndSettle(t, 'Strength block');
      await tapAndSettle(t, 'Evaluate week');
    }

    testWidgets('feedback saved but the evaluation failed: said — not silence',
        (t) async {
      server.failing.add('evaluate_week');
      await evaluate(t);
      expect(server.calls, containsAll(['weekly_feedback', 'evaluate_week']),
          reason: 'premise');
      expect(
          find.text(
              'Your feedback was saved, but the evaluation failed to load. '
              'Try again.'),
          findsOneWidget,
          reason: 'THE defect: the spinner stopped and nothing was said');
      expect(origins(), contains('CoachProgramService.evaluateWeek'));
    });

    testWidgets('a failed feedback save is recorded (said as a failure)',
        (t) async {
      server.failing.add('weekly_feedback');
      await evaluate(t);
      // M23 · C-10: said in the app's own failure sentence, no longer as a
      // developer's "apply migration 094" (m23_p3_c10_no_migration_text_test).
      expect(
          find.text("Couldn't save the feedback — try again in a moment. "
              'If it keeps happening, contact support.'),
          findsOneWidget);
      expect(server.calls, isNot(contains('evaluate_week')));
      expect(origins(), contains('CoachProgramService.submitWeeklyFeedback'),
          reason: 'THE defect: swallowed, unrecorded');
    });

    testWidgets(
        'a failed regeneration says it failed — not "unavailable — apply '
        'migration 094"', (t) async {
      server.answers['evaluate_week'] = reduce;
      server.failing.add('regenerate_program');
      await evaluate(t);
      await tapAndSettle(t, 'Apply');
      expect(server.calls, contains('regenerate_program'), reason: 'premise');
      expect(find.textContaining('Regeneration unavailable'), findsNothing,
          reason: 'THE defect: a failed request read as "unavailable"');
      expect(find.text('Regeneration failed. Try again.'), findsOneWidget);
      expect(origins(), contains('CoachProgramService.regenerateProgram'));
    });

    testWidgets('control: an evaluation is shown, nothing said or recorded',
        (t) async {
      server.answers['evaluate_week'] = reduce;
      await evaluate(t);
      expect(find.text('REDUCE VOLUME'), findsOneWidget);
      expect(find.textContaining('failed'), findsNothing);
      expect(failures, isEmpty);
    });

    testWidgets('control: an applied regeneration reads as before', (t) async {
      server.answers['evaluate_week'] = reduce;
      server.answers['regenerate_program'] = {
        'status': 'applied',
        'version': 3,
        'diff': <Object>[],
      };
      await evaluate(t);
      await tapAndSettle(t, 'Apply');
      expect(find.text('Applied — future weeks regenerated (v3).'),
          findsOneWidget);
      expect(failures, isEmpty);
    });
  });
}
