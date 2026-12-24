// Mission 23 · P3 · C-10 (category-1 part) · Continuous Coaching told a coach
// to "apply migration 094".
//
// continuous_coaching_screen.dart said "Feedback save failed — apply
// migration 094." when the week's feedback did not save, and "Regeneration
// unavailable — apply migration 094." for a regenerate_program answer it did
// not know: a developer's step, shown to a coach. Both now say the app's own
// failure sentence, `couldntMessage(...)` (section_load_failure.dart), in the
// failure colour. NOT changed here (owner copy, M21 C-10 part 2): Weekly
// Review's 'no_feedback' sentence and a distinct message for a 42501 refusal.
//
// Harness: m17_coach_review_failures_test.dart's (the real screen, signed in
// as a coach, over the row-checking PostgREST answering RPCs by name),
// copied. MOCKED.
// HOW TO SEE IT FAIL: the worktree's continuous_coaching_screen.dart
// (logs/C-10_before.log).
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000cc010';

const _fail = Color(0xFFEF4444);
const _pass = Color(0xFF10B981);

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// RPC name → body answered (200). Absent → `{}`.
  final answers = <String, Object?>{};

  /// Names answered 500.
  final failing = <String>{};
  final calls = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final path = request.url.path;
    final name = path.split('/').last;
    final handled = path.contains('/rest/v1/rpc/') ||
        (name == 'weekly_feedback' && request.method != 'GET');
    if (!handled) return super.send(request);
    calls.add(name);
    if (failing.contains(name)) {
      return Future.value(_json(
          {'message': 'refused', 'code': '42501', 'error': 'refused'},
          500,
          request));
    }
    if (name == 'weekly_feedback') {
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

  const reduce = {
    'action': 'REDUCE_VOLUME',
    'reason': 'Recovery is low',
    'needs_approval': false,
    'coaching_mode': 'auto',
    'affected_weeks': [2, 8],
    'rules_triggered': ['R-recovery'],
  };

  Future<void> tapAndSettle(WidgetTester t, String text) async {
    await t.tap(find.text(text));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  Future<void> evaluate(WidgetTester t) async {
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
      ],
      child: const MaterialApp(home: ContinuousCoachingScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Strength block'), findsOneWidget, reason: 'premise');
    await tapAndSettle(t, 'Strength block');
    await tapAndSettle(t, 'Evaluate week');
  }

  Color? colourOf(WidgetTester t, String text) =>
      t.widget<Text>(find.text(text)).style?.color;

  testWidgets(
      'a failed feedback save: the app\'s failure sentence, no '
      '"apply migration"', (t) async {
    server.failing.add('weekly_feedback');
    await evaluate(t);
    expect(server.calls, contains('weekly_feedback'), reason: 'premise');
    expect(server.calls, isNot(contains('evaluate_week')));
    expect(find.textContaining('migration'), findsNothing,
        reason: 'THE defect: a developer instruction shown to a coach');
    final said = couldntMessage('save the feedback', null);
    expect(
        said,
        "Couldn't save the feedback — try again in a moment. If it keeps "
        'happening, contact support.');
    expect(find.text(said), findsOneWidget);
    expect(colourOf(t, said), _fail, reason: 'said as a failure');
    expect(failures.map((f) => f.origin),
        contains('CoachProgramService.submitWeeklyFeedback'),
        reason: 'still recorded (CC-1)');
  });

  testWidgets(
      'a regenerate_program answer it does not know: the failure '
      'sentence, no "apply migration"', (t) async {
    server.answers['evaluate_week'] = reduce;
    server.answers['regenerate_program'] = {'status': 'something_else'};
    await evaluate(t);
    await tapAndSettle(t, 'Apply');
    expect(server.calls, contains('regenerate_program'), reason: 'premise');
    expect(find.textContaining('migration'), findsNothing,
        reason:
            'THE defect: "Regeneration unavailable — apply migration 094."');
    final said = couldntMessage('regenerate the program', null);
    expect(find.text(said), findsOneWidget);
    expect(colourOf(t, said), _fail, reason: 'said as a failure');
  });

  testWidgets('control: an applied regeneration reads as before, as success',
      (t) async {
    server.answers['evaluate_week'] = reduce;
    server.answers['regenerate_program'] = {
      'status': 'applied',
      'version': 3,
      'diff': <Object>[],
    };
    await evaluate(t);
    await tapAndSettle(t, 'Apply');
    const said = 'Applied — future weeks regenerated (v3).';
    expect(find.text(said), findsOneWidget);
    expect(colourOf(t, said), _pass);
    expect(failures, isEmpty);
  });

  testWidgets('control: a failed regeneration reads as before (CC-1)',
      (t) async {
    server.answers['evaluate_week'] = reduce;
    server.failing.add('regenerate_program');
    await evaluate(t);
    await tapAndSettle(t, 'Apply');
    const said = 'Regeneration failed. Try again.';
    expect(find.text(said), findsOneWidget);
    expect(colourOf(t, said), _fail);
  });
}
