// Mission 24 · M23-NF-10 (WM-3) · an offline feedback save on Continuous
// Coaching got the generic sentence, not the connection hint.
//
// CoachProgramService.submitWeeklyFeedback recorded the error and answered
// `false`, so the screen called `couldntMessage('save the feedback', null)`:
// "… try again in a moment. If it keeps happening, contact support." even
// when the request never left the device. The service now leaves the caught
// error in `lastError` (as CustomExerciseService does) and the screen passes
// it to couldntMessage, whose existing connection hint is said only for a
// failure that IS the connection (isNetworkFailure). The words are the
// app's: the sentence (owner string, M23 WM-2) is unchanged; only which
// existing tail couldntMessage appends is chosen by the error.
//
// Harness: m23_p3_c10_no_migration_text_test.dart's (the real screen and the
// real service, over the row-checking PostgREST), copied. MOCKED.
// HOW TO SEE IT FAIL: the worktree's continuous_coaching_screen.dart and
// coach_program_service.dart before M24 (logs/NF-10_before.log).
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000cc024';

const _fail = Color(0xFFEF4444);

/// The connection hint and the generic one, as couldntMessage says them
/// (section_load_failure.dart: SectionLoadFailure.networkHint /
/// otherwiseHint).
const _offline =
    "Couldn't save the feedback — check your connection and try again.";
const _generic = "Couldn't save the feedback — try again in a moment. "
    'If it keeps happening, contact support.';

const _reduce = {
  'action': 'REDUCE_VOLUME',
  'reason': 'Recovery is low',
  'needs_approval': false,
  'coaching_mode': 'auto',
  'affected_weeks': [2, 8],
  'rules_triggered': ['R-recovery'],
};

enum _Fails { none, offline, refused, unexpected }

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  _Fails feedback = _Fails.none;
  final calls = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final path = request.url.path;
    final name = path.split('/').last;
    final handled = path.contains('/rest/v1/rpc/') ||
        (name == 'weekly_feedback' && request.method != 'GET');
    if (!handled) return super.send(request);
    calls.add(name);
    if (name == 'weekly_feedback') {
      switch (feedback) {
        case _Fails.offline:
          // The request never reached the server.
          throw http.ClientException('Connection refused', request.url);
        case _Fails.refused:
          // RLS refusing the write (as m17/C-10 answer it).
          return Future.value(_json(
              {'message': 'refused', 'code': '42501', 'error': 'refused'},
              500,
              request));
        case _Fails.unexpected:
          throw StateError('something else went wrong');
        case _Fails.none:
          return Future.value(http.StreamedResponse(const Stream.empty(), 204,
              request: request));
      }
    }
    return Future.value(
        _json(name == 'evaluate_week' ? _reduce : const {}, 200, request));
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
      ..feedback = _Fails.none
      ..calls.clear();
    server.reads['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': _uid},
    ];
    failures.clear();
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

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

  Iterable<AppFailure> recorded() => failures
      .where((f) => f.origin == 'CoachProgramService.submitWeeklyFeedback');

  void notSaved(WidgetTester t) {
    expect(server.calls, contains('weekly_feedback'), reason: 'premise');
    expect(server.calls, isNot(contains('evaluate_week')),
        reason: 'nothing goes on as if it were saved');
    expect(find.textContaining('saved'), findsNothing,
        reason: 'never reported as saved');
    expect(find.textContaining('migration'), findsNothing);
  }

  testWidgets('offline: the connection hint, as a failure, recorded once',
      (t) async {
    server.feedback = _Fails.offline;
    await evaluate(t);
    notSaved(t);
    expect(find.text(_offline), findsOneWidget,
        reason: 'THE defect: an offline save was told "try again in a '
            'moment … contact support"');
    expect(find.text(_generic), findsNothing);
    expect(colourOf(t, _offline), _fail);
    expect(recorded(), hasLength(1));
    expect(recorded().single.error, isA<http.ClientException>());
  });

  testWidgets('a server refusal (42501) keeps its current wording', (t) async {
    server.feedback = _Fails.refused;
    await evaluate(t);
    notSaved(t);
    expect(find.text(_generic), findsOneWidget);
    expect(find.text(_offline), findsNothing);
    expect(colourOf(t, _generic), _fail);
    expect(recorded(), hasLength(1));
    expect(recorded().single.error, isA<PostgrestException>());
  });

  testWidgets('an unexpected error: the generic sentence, recorded once',
      (t) async {
    server.feedback = _Fails.unexpected;
    await evaluate(t);
    notSaved(t);
    expect(find.text(_generic), findsOneWidget);
    expect(find.text(_offline), findsNothing);
    expect(colourOf(t, _generic), _fail);
    expect(recorded(), hasLength(1));
    expect(recorded().single.error, isA<StateError>());
  });

  testWidgets(
      'offline, then a refusal: the second says the refusal\'s words '
      '(the earlier error is not carried over)', (t) async {
    server.feedback = _Fails.offline;
    await evaluate(t);
    expect(find.text(_offline), findsOneWidget, reason: 'premise');
    server.feedback = _Fails.refused;
    await tapAndSettle(t, 'Evaluate week');
    expect(find.text(_generic), findsOneWidget);
    expect(find.text(_offline), findsNothing);
    expect(recorded(), hasLength(2), reason: 'each failure once');
  });

  testWidgets('control: a saved week goes on to the evaluation', (t) async {
    await evaluate(t);
    expect(server.calls, ['weekly_feedback', 'evaluate_week']);
    expect(find.textContaining("Couldn't save"), findsNothing);
    expect(recorded(), isEmpty);
  });
}
