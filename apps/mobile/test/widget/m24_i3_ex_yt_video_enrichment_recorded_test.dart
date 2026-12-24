import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_database_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 3 · D · M23-EX-YT (recording part) · a failed bulk video
// enrichment was recorded nowhere.
//
// Exercise Database → the staff video button runs enrich-exercise-videos in
// batches of 40 names. CustomExerciseService.enrichExerciseVideos caught any
// failure as `lastError = e; return null` — unrecorded, and the screen does
// not record either. It now records through the service's `_failed`, once
// per failed run (the screen stops at the first failed batch).
//
// NOT changed here: the SnackBar's "check YOUTUBE_API_KEY / deploy." wording.
// No existing "Couldn't <doWhat>" phrase in the app names this action (the
// control is an unlabelled icon), so a new sentence is owner copy (class 2,
// with M23-CO-MIGTEXTS). This file asserts no wording of that SnackBar.
//
// MOCKED: the row-checking PostgREST (signed in as a coach), answering the
// enrich-exercise-videos function per call; the failure sink; path_provider
// never answers (the library cards' image cache waits, as in
// m18_a11y_names_and_roles_test), since the run is waited for in real time.
// HOW TO SEE IT FAIL: custom_exercise_service.dart from
// cplus-run/mission24/impl/I3_DE/before/ — nothing is recorded.

const _uid = '00000000-0000-4000-8000-0000000e2401';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// The n-th enrich-exercise-videos call gets answers[n] (status, body);
  /// past the end, the last one.
  final answers = <(int, Object?)>[];
  var invokes = 0;

  @override
  void reset() {
    super.reset();
    answers.clear();
    invokes = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/functions/v1/enrich-exercise-videos')) {
      final (status, body) = answers[invokes.clamp(0, answers.length - 1)];
      invokes++;
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(body))), status,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

const _refused = (500, {'error': 'boom'});
const _ok = (200, {'updated': 3});

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> origins() => reported.map((f) => f.origin).toList();

  /// Opens Exercise Database as a coach, taps the video button and waits for
  /// the run's SnackBar (said after the last batch).
  Future<void> runEnrichment(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const ExerciseDatabaseScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        myExercisesProvider.overrideWith((ref) async => const []),
        globalApprovedExercisesProvider.overrideWith((ref) async => const []),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await pumpUntil(t,
        () => find.byIcon(Icons.video_library_outlined).evaluate().isNotEmpty,
        what: 'the staff video button');
    await t.tap(find.byIcon(Icons.video_library_outlined));
    await pumpUntil(t, () => find.byType(SnackBar).evaluate().isNotEmpty,
        what: 'the enrichment SnackBar');
    await t.pump();
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('a refused first batch is recorded, once', (t) async {
    server.answers.add(_refused);
    await runEnrichment(t);
    expect(server.invokes, 1, reason: 'premise: the run stops at a failure');
    expect(find.textContaining('Video enrichment done'), findsNothing,
        reason: 'premise: the failure path ran');
    expect(origins(), ['CustomExerciseService.enrichExerciseVideos'],
        reason: 'THE defect: the failure was recorded nowhere');
    expect(reported.single.error, isA<FunctionException>());
    await unmount(t);
  });

  testWidgets('a later batch refused: recorded once, for that batch',
      (t) async {
    server.answers
      ..add(_ok)
      ..add(_refused);
    await runEnrichment(t);
    expect(server.invokes, 2,
        reason: 'premise: the library is more than one batch of 40');
    expect(origins(), ['CustomExerciseService.enrichExerciseVideos']);
    await unmount(t);
  });

  testWidgets('control: every batch answered — nothing recorded', (t) async {
    server.answers.add(_ok);
    await runEnrichment(t);
    expect(server.invokes, greaterThanOrEqualTo(2));
    expect(find.textContaining('Video enrichment done'), findsOneWidget);
    expect(reported, isEmpty);
    await unmount(t);
  });
}
